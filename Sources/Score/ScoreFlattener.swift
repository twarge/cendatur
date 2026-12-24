import CoreGraphics
import Foundation
import ImageIO

/// Turns a photo of an open score into flat pages: straight staves, upright
/// bar lines, even lighting, and everything its true width right up to the
/// binding.
nonisolated enum ScoreFlattener {
    struct Page {
        let image: CGImage
        /// Taking the staves to be 7 mm high, as most are.
        let dpi: Double
        /// The page's edges were seen above and below, so its height is the
        /// paper's.
        let hasFullHeight: Bool
        /// How far the staves were from straight once flat, in millimetres.
        let error: Double
        /// Where the music is, as fractions of the page from its bottom left
        /// corner.
        let staves: [CGRect]
    }

    /// How much is left off at each edge of the page, in millimetres, to be
    /// clear of what the book lies on.
    static let edgeTrim = 0.6
    /// The usual height of a staff is 7 mm.
    private static let staffSpacing = 1.75

    /// - Parameter focalLength: as for 35 mm film, if the photo says.
    /// - Returns: the pages in the photo, left to right; none if it hasn't
    ///   enough staves to go by.
    static func pages(in photo: CGImage, focalLength: Double?) -> [Page] {
        guard let survey = StaffFinder.survey(photo),
            let upright = survey.isSideways ? photo.rotated(byDegreesClockwise: 90) : photo,
            let finder = StaffFinder(upright, spacing: survey.spacing),
            let source = Photo(upright)
        else { return [] }
        let diagonal = hypot(Double(upright.width), Double(upright.height))
        return finder.pages.compactMap { page in
            guard page.staves.count >= 3 else { return nil }
            let spacings = page.staves.map(\.spacing).sorted()
            let scale = spacings[spacings.count / 2] / finder.scale / staffSpacing
            let sightings = finder.sightings(on: page.staves)
            // A phone's main camera and most webcams are near 27 mm.
            guard
                let fit = ScoreFit(
                    sightings, focal: (focalLength ?? 27) * diagonal / 43.27,
                    fitsFocal: focalLength == nil,
                    centre: (Double(upright.width - 1) / 2, Double(upright.height - 1) / 2),
                    scale: scale),
                fit.residual / scale < 0.25
            else { return nil }
            return flatten(
                source, with: fit, sightings: sightings, scale: scale, reach: page.reach)
        }
    }

    // MARK: - Edges

    /// The part of the flat page to keep, in nominal millimetres.
    private struct Extent {
        var left: Double, right: Double, top: Double, bottom: Double
        var hasFullHeight: Bool
    }

    private static func extent(
        _ photo: Photo, _ fit: ScoreFit, sightings: [ScoreFit.Sighting],
        reach: ClosedRange<Double>
    ) -> Extent {
        let places = sightings.filter { !$0.isBar }.map { fit.flat(x: $0.x, y: $0.y) }
        let left = places.map(\.u).min()!, right = places.map(\.u).max()!
        let top = places.map(\.v).min()!, bottom = places.map(\.v).max()!
        let step = 0.5

        /// How far out from the print the paper goes: to where the photo turns
        /// dark all along the page, or stops.
        func edge(upTo limit: Double, _ place: (_ along: Double, _ out: Double) -> (Double, Double))
            -> Double? {
            var recent: [Double] = []
            var darkFrom: Double?
            for i in 0..<Int(limit / step) {
                let out = Double(i) * step
                let levels = stride(from: 0.06, to: 0.95, by: 0.02).map { along -> Double in
                    let (u, v) = place(along, out)
                    let (x, y) = fit.pixel(u: u, v: v)
                    return reach.contains(x) ? photo.brightness(x, y) ?? 0 : 0
                }.sorted()
                let level = levels[levels.count / 2]
                let paper = recent.isEmpty ? level : recent.sorted()[recent.count / 2]
                if level < 0.72 * paper {
                    let start = darkFrom ?? out
                    darkFrom = start
                    if out - start >= 1.5 || level == 0 { return start }
                } else {
                    darkFrom = nil
                    recent.append(level)
                    if recent.count > 10 { recent.removeFirst() }
                }
            }
            return nil
        }
        let width = right - left, height = bottom - top
        let atLeft = edge(upTo: 45) { (left - $1, top + $0 * height) }
        let atRight = edge(upTo: 45) { (right + $1, top + $0 * height) }
        let atTop = edge(upTo: 120) { (left + $0 * width, top - $1) }
        let atBottom = edge(upTo: 120) { (left + $0 * width, bottom + $1) }
        // Paper on something as pale as itself shows no edge, and gets
        // ordinary margins.
        func margin(_ edge: Double?, else usual: Double) -> Double { edge.map { $0 - edgeTrim } ?? usual }
        return Extent(
            left: left - margin(atLeft, else: 14), right: right + margin(atRight, else: 14),
            top: top - margin(atTop, else: 30), bottom: bottom + margin(atBottom, else: 20),
            hasFullHeight: atTop != nil && atBottom != nil)
    }

    // MARK: - Resampling

    private static func flatten(
        _ photo: Photo, with fit: ScoreFit, sightings: [ScoreFit.Sighting], scale: Double,
        reach: ClosedRange<Double>
    ) -> Page? {
        let extent = extent(photo, fit, sightings: sightings, reach: reach)
        // As fine as the photo, and never too coarse for a clean edge in
        // black and white.
        let size = staffSpacing / flatSpacing(fit, sightings)
        let dpi = min(max(scale * 25.4 * 1.1 / size, 200), 400).rounded()
        let perMM = dpi / 25.4 * size
        let width = Int((extent.right - extent.left) * perMM)
        let height = Int((extent.bottom - extent.top) * perMM)
        guard width > 50, height > 50, width < 12000, height < 12000 else { return nil }

        // Where each eighth pixel comes from; those between are near enough
        // to evenly spaced. The photo is resampled just the once, so nothing
        // is blurred twice.
        let cell = 8
        let columns = width / cell + 2, rows = height / cell + 2
        let grid = [SIMD2<Double>](unsafeUninitializedCapacity: columns * rows) { buffer, count in
            nonisolated(unsafe) let grid = buffer
            DispatchQueue.concurrentPerform(iterations: rows) { row in
                for column in 0..<columns {
                    let (x, y) = fit.pixel(
                        u: extent.left + (Double(column * cell) + 0.5) / perMM,
                        v: extent.top + (Double(row * cell) + 0.5) / perMM)
                    (grid.baseAddress! + row * columns + column).initialize(to: SIMD2(x, y))
                }
            }
            count = columns * rows
        }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let output = buffer
            DispatchQueue.concurrentPerform(iterations: height) { y in
                let row = y / cell
                let down = Double(y % cell) / Double(cell)
                for x in 0..<width {
                    let at = row * columns + x / cell
                    let along = Double(x % cell) / Double(cell)
                    let above = grid[at] + (grid[at + 1] - grid[at]) * along
                    let below =
                        grid[at + columns] + (grid[at + columns + 1] - grid[at + columns]) * along
                    let place = above + (below - above) * down
                    photo.sample(place.x, place.y, into: output, at: (y * width + x) * 4)
                }
            }
        }
        evenOut(&pixels, width: width, height: height, cell: Int(2 * perMM))
        guard let image = makeImage(pixels, width: width, height: height) else { return nil }
        return Page(
            image: image, dpi: dpi, hasFullHeight: extent.hasFullHeight,
            error: fit.residual / scale * size,
            staves: staves(fit, sightings).map { staff in
                let height = extent.bottom - extent.top
                return CGRect(
                    x: 0, y: (extent.bottom - staff.upperBound) / height, width: 1,
                    height: (staff.upperBound - staff.lowerBound) / height)
            })
    }

    /// How far down the flat page each staff reaches, with room above and
    /// below for the notes that don't fit on it but not for the words between
    /// staves.
    private static func staves(_ fit: ScoreFit, _ sightings: [ScoreFit.Sighting])
        -> [ClosedRange<Double>] {
        let spacing = flatSpacing(fit, sightings)
        let room = 1.5 * spacing
        var staves: [ClosedRange<Double>] = []
        for height in lineHeights(fit, sightings) {
            let around = (height - room)...(height + room)
            if let last = staves.last, height - (last.upperBound - room) < 2.5 * spacing {
                staves[staves.count - 1] = last.lowerBound...around.upperBound
            } else {
                staves.append(around)
            }
        }
        return staves
    }

    /// How far down the flat page each staff line is, from the top.
    private static func lineHeights(_ fit: ScoreFit, _ sightings: [ScoreFit.Sighting]) -> [Double] {
        Dictionary(grouping: sightings.filter { !$0.isBar }, by: \.line).values
            .map { line in
                line.reduce(0) { $0 + fit.flat(x: $1.x, y: $1.y).v } / Double(line.count)
            }
            .sorted()
    }

    /// Between one staff line and the next on the flat page, in the fit's own
    /// millimetres, which are only roughly true ones.
    private static func flatSpacing(_ fit: ScoreFit, _ sightings: [ScoreFit.Sighting]) -> Double {
        let heights = lineHeights(fit, sightings)
        // Four gaps in five are within a staff.
        let gaps = zip(heights.dropFirst(), heights).map { $0 - $1 }.filter { $0 > 0.4 }.sorted()
        return gaps.isEmpty ? staffSpacing : gaps[gaps.count * 2 / 5]
    }

    /// Takes out the shading a curved page has, by the brightness of the paper
    /// around each spot. The paper keeps its colour.
    private static func evenOut(_ pixels: inout [UInt8], width: Int, height: Int, cell: Int) {
        let columns = width / cell + 2, rows = height / cell + 2
        pixels.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let pixels = buffer
            func level(_ at: Int) -> Int {
                (54 * Int(pixels[at]) + 183 * Int(pixels[at + 1]) + 19 * Int(pixels[at + 2])) >> 8
            }
            var paper = [Double](repeating: 0, count: columns * rows)
            for row in 0..<rows {
                for column in 0..<columns {
                    var counts = [Int](repeating: 0, count: 256)
                    var total = 0
                    let across = max(0, (column - 1) * cell)..<max(0, min(width, (column + 1) * cell))
                    let down = max(0, (row - 1) * cell)..<max(0, min(height, (row + 1) * cell))
                    for y in stride(from: down.lowerBound, to: down.upperBound, by: 3) {
                        for x in stride(from: across.lowerBound, to: across.upperBound, by: 3) {
                            let at = (y * width + x) * 4
                            // Clear where the photo had nothing to show.
                            guard pixels[at + 3] == 255 else { continue }
                            counts[level(at)] += 1
                            total += 1
                        }
                    }
                    var left = total * 15 / 100
                    var value = 255
                    while value > 0, left >= counts[value] {
                        left -= counts[value]
                        value -= 1
                    }
                    paper[row * columns + column] = total > 20 ? Double(value) : 0
                }
            }
            // Solid black, or a place out of the photo, says nothing of the
            // paper there: it's taken to be as elsewhere.
            let known = paper.filter { $0 > 0 }.sorted()
            guard !known.isEmpty else { return }
            let typical = known[known.count / 2]
            for i in paper.indices where paper[i] < 0.25 * typical { paper[i] = typical }
            let levels = paper
            DispatchQueue.concurrentPerform(iterations: height) { y in
                let row = y / cell
                let down = Double(y % cell) / Double(cell)
                for x in 0..<width {
                    let at = row * columns + x / cell
                    let along = Double(x % cell) / Double(cell)
                    let above = levels[at] + (levels[at + 1] - levels[at]) * along
                    let below =
                        levels[at + columns]
                        + (levels[at + columns + 1] - levels[at + columns]) * along
                    let gain = 244 / (above + (below - above) * down)
                    let pixel = (y * width + x) * 4
                    for channel in pixel..<(pixel + 3) {
                        pixels[channel] =
                            pixels[pixel + 3] == 255
                            ? UInt8(min(255, Double(pixels[channel]) * gain)) : 244
                    }
                    pixels[pixel + 3] = 255
                }
            }
        }
    }

    private static func makeImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: Photo.space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// A photo's pixels in color, to be read from anywhere between them.
nonisolated private struct Photo {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        (self.width, self.height) = (width, height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { raw in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: Self.space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        self.pixels = pixels
    }

    /// From 0 to 255; nil out of the picture.
    func brightness(_ x: Double, _ y: Double) -> Double? {
        guard x >= 0, y >= 0, x < Double(width), y < Double(height) else { return nil }
        let at = (Int(y) * width + Int(x)) * 4
        return 0.21 * Double(pixels[at]) + 0.72 * Double(pixels[at + 1])
            + 0.07 * Double(pixels[at + 2])
    }

    /// Bicubic, which keeps a thin line crisper than averaging its neighbours
    /// does. Marks the pixel clear when it's out of the picture.
    func sample(
        _ x: Double, _ y: Double, into output: UnsafeMutableBufferPointer<UInt8>, at index: Int
    ) {
        guard x >= 1, y >= 1, x < Double(width - 2), y < Double(height - 2) else {
            output[index + 3] = 0
            return
        }
        let column = Int(x), row = Int(y)
        let across = Self.weights(Float(x - Double(column)))
        let down = Self.weights(Float(y - Double(row)))
        pixels.withUnsafeBufferPointer { pixels in
            var sum = SIMD4<Float>.zero
            for j in 0..<4 {
                var line = SIMD4<Float>.zero
                var at = ((row + j - 1) * width + column - 1) * 4
                for i in 0..<4 {
                    let pixel = SIMD4<Float>(
                        Float(pixels[at]), Float(pixels[at + 1]), Float(pixels[at + 2]), 0)
                    line += pixel * across[i]
                    at += 4
                }
                sum += line * down[j]
            }
            for channel in 0..<3 {
                output[index + channel] = UInt8(min(max(sum[channel], 0), 255))
            }
        }
    }

    private static func weights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t, t3 = t2 * t
        return SIMD4(
            -0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t,
            0.5 * t3 - 0.5 * t2)
    }
}
