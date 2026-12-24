import CoreGraphics
import CoreText
import Foundation

@testable import Cendatur

/// A made-up photo of an open score, whose every line's true place is known.
///
/// The page is drawn flat, laid over a bent surface as a fine mesh, and the
/// mesh drawn as a camera would see it: nothing here uses the code that
/// flattens it again.
nonisolated struct ScorePhoto {
    static let pageWidth = 228.0
    static let pageHeight = 305.0
    static let staffWidth = 14.0...216.0

    /// Where the pages are, by how far they are to the right of the binding.
    enum Side { case left, right }

    var sides: [Side] = [.right]
    var width = 1800
    var height = 2400
    var focal = 3000.0
    /// Millimetres above the binding, and to the right of it.
    var cameraHeight = 420.0
    var cameraX = 114.0
    var tilt = 0.0
    var roll = 0.0
    /// The angle between the page and the lines it bends along.
    var skew = 0.0
    /// How far the paper ripples, in millimetres.
    var cockle = 0.0
    var noise = 2.0
    var staffCount = 12
    /// Lines of words at the head of the page, above its first staff.
    var heading: [String] = []
    /// Points looked at along each side of a pixel.
    var samples = 2
    /// A page bent some other way than evenly along the binding.
    var surface: ((Double, Double) -> SIMD3<Double>)?

    /// The top line of each staff, in millimetres down the page.
    var staffTops: [Double] {
        (0..<staffCount).map { 24 + Double($0) * 22.8 }
    }

    /// Bar lines, in millimetres from the binding; every staff has others.
    func barLines(onStaff staff: Int) -> [Double] {
        [14.2, 61 + Double(staff * 7 % 13), 108 + Double(staff * 5 % 17), 160 + Double(staff * 3 % 11), 215.8]
    }

    private static let pixelsPerMM = 16.0

    /// The page as printed, rows from the top.
    private func drawPage() -> [UInt8] {
        let scale = Self.pixelsPerMM
        let width = Int(Self.pageWidth * scale), height = Int(Self.pageHeight * scale)
        var pixels = [UInt8](repeating: 255, count: width * height)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.setFillColor(gray: 0.06, alpha: 1)
            let font = CTFontCreateWithName("Times New Roman" as CFString, 6, nil)
            for (row, words) in heading.enumerated() {
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(x: 60, y: 10 + 7 * Double(row))
                CTLineDraw(
                    CTLineCreateWithAttributedString(
                        NSAttributedString(string: words, attributes: [.font: font])), context)
            }
            for (staff, top) in staffTops.enumerated() {
                for line in 0..<5 {
                    context.fill(
                        CGRect(
                            x: Self.staffWidth.lowerBound, y: top + 1.75 * Double(line) - 0.075,
                            width: Self.staffWidth.upperBound - Self.staffWidth.lowerBound,
                            height: 0.15))
                }
                let bars = barLines(onStaff: staff)
                for bar in bars {
                    context.fill(CGRect(x: bar - 0.12, y: top, width: 0.24, height: 7))
                }
                // Notes in beamed pairs, their stems too short to pass for
                // bar lines.
                for i in 0..<20 where bars.allSatisfy({ abs($0 - 24 - Double(i) * 9.4) > 5 }) {
                    let x = 24 + Double(i) * 9.4
                    let y = top + 0.875 * Double(4 + (i * 5 + staff) % 5)
                    for dx in [0.0, 3.4] {
                        context.fillEllipse(in: CGRect(x: x + dx - 1.1, y: y - 0.8, width: 2.2, height: 1.6))
                        context.fill(CGRect(x: x + dx + 0.9, y: y - 5, width: 0.16, height: 5))
                    }
                    context.fill(CGRect(x: x + 0.9, y: y - 5, width: 3.56, height: 0.8))
                }
            }
        }
        return pixels
    }

    /// The paper's rise from the binding: steep at first, then falling away.
    private static let profile: [SIMD2<Double>] = {
        var points = [SIMD2(0.0, 0.0)]
        for i in 0..<2600 {
            let s = (Double(i) + 0.5) * 0.1
            let degrees = 58 * exp(-s / 20) - 4 * (1 - exp(-s / 90))
            let angle = degrees * .pi / 180
            points.append(points[i] + SIMD2(cos(angle), sin(angle)) * 0.1)
        }
        return points
    }()

    private func place(_ u: Double, _ v: Double) -> SIMD3<Double> {
        if let surface { return surface(u, v) }
        let middle = v - Self.pageHeight / 2
        let s = max(0, u * cos(skew) + middle * sin(skew) + 5)
        let t = middle * cos(skew) - u * sin(skew)
        let at = min(s / 0.1, Double(Self.profile.count - 2))
        let i = Int(at)
        let point = Self.profile[i] + (Self.profile[i + 1] - Self.profile[i]) * (at - Double(i))
        return SIMD3(point.x, t, point.y + cockle * sin(s / 11 + 0.7) * sin(t / 15 + 0.3))
    }

    private func project(_ point: SIMD3<Double>) -> SIMD2<Double> {
        // Standing off to one side when tilted, to keep the page in the middle.
        let z = cameraHeight - point.z
        let x = point.x - cameraX - cameraHeight * tan(tilt) * sin(roll)
        let y = point.y + cameraHeight * tan(tilt) * cos(roll)
        let turnedX = x * cos(roll) + y * sin(roll)
        let turnedY = y * cos(roll) - x * sin(roll)
        let depth = z * cos(tilt) + turnedY * sin(tilt)
        let down = turnedY * cos(tilt) - z * sin(tilt)
        return SIMD2(
            Double(width) / 2 + focal * turnedX / depth,
            Double(height) / 2 + focal * down / depth)
    }

    /// The photo, in color: cream paper, lit from one side, on a dark table.
    func render() -> CGImage {
        let page = drawPage()
        let pageWidth = Int(Self.pageWidth * Self.pixelsPerMM)
        let pageRows = Int(Self.pageHeight * Self.pixelsPerMM)
        // Brightness of each quarter pixel added up, and how many had paper.
        var light = [Float](repeating: 0, count: width * height)
        var covered = [UInt8](repeating: 0, count: width * height)
        let step = 1.5
        let columns = Int(Self.pageWidth / step), rows = Int(Self.pageHeight / step)
        for side in sides {
            let sign = side == .right ? 1.0 : -1.0
            var mesh: [SIMD2<Double>] = []
            var shade: [Double] = []
            for row in 0...rows {
                for column in 0...columns {
                    let u = Double(column) * step, v = Double(row) * step
                    var point = place(u, v)
                    let beyond = place(u + 0.5, v)
                    point.x *= sign
                    mesh.append(project(point))
                    let slope = atan2(beyond.z - point.z, abs(beyond.x) - abs(point.x))
                    shade.append(0.62 + 0.32 * cos(slope * sign - 0.4) - 0.0004 * v)
                }
            }
            for row in 0..<rows {
                for column in 0..<columns {
                    let at = row * (columns + 1) + column
                    for corners in [[0, 1, columns + 1], [columns + 2, columns + 1, 1]] {
                        let a = mesh[at + corners[0]]
                        let ab = mesh[at + corners[1]] - a, ac = mesh[at + corners[2]] - a
                        let area = ab.x * ac.y - ab.y * ac.x
                        let points = corners.map { mesh[at + $0] * Double(samples) }
                        let xs = points.map(\.x), ys = points.map(\.y)
                        let top = max(0, Int(ys.min()!.rounded(.up)))
                        let bottom = min(height * samples - 1, Int(ys.max()!))
                        let left = max(0, Int(xs.min()!.rounded(.up)))
                        let right = min(width * samples - 1, Int(xs.max()!))
                        guard top <= bottom, left <= right, abs(area) > 1e-9 else { continue }
                        let isFirst = corners[0] == 0
                        for y in top...bottom {
                            for x in left...right {
                                let p = SIMD2(Double(x), Double(y)) / Double(samples) - a
                                let b = (p.x * ac.y - p.y * ac.x) / area
                                let c = (ab.x * p.y - ab.y * p.x) / area
                                guard b >= 0, c >= 0, b + c < 1 else { continue }
                                let across = isFirst ? b : 1 - b, down = isFirst ? c : 1 - c
                                let u = (Double(column) + across) * step
                                let v = (Double(row) + down) * step
                                let printed = side == .right ? u : Self.pageWidth - u
                                let px = min(pageWidth - 1, Int(printed * Self.pixelsPerMM))
                                let py = min(pageRows - 1, Int(v * Self.pixelsPerMM))
                                let pixel = (y / samples) * width + x / samples
                                light[pixel] += Float(page[py * pageWidth + px]) * Float(shade[at])
                                covered[pixel] += 1
                            }
                        }
                    }
                }
            }
        }
        var random = SystemRandomNumberGenerator.seeded(5)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let full = Float(samples * samples)
        for i in light.indices {
            let paper = min(Float(covered[i]), full)
            let grain = Float(noise) * Float.random(in: -1.7...1.7, using: &random)
            let value = light[i] / max(full, Float(covered[i])) + 38 * (1 - paper / full) + grain
            for (channel, tint) in [Float(1), 0.97, 0.88].enumerated() {
                pixels[i * 4 + channel] = UInt8(min(255, max(0, value * tint)))
            }
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)!
    }

    // MARK: - Judging a flattened page

    struct Verdict {
        var staves: Int
        var bars: Int
        /// How far the staff lines stray up and down, and the bar lines side
        /// to side, from where they were printed: root mean square and worst,
        /// in millimetres, once the page is scaled to its true size.
        var vertical: Double
        var horizontal: Double
        var worst: Double
        /// The page's true millimetres to each of the flattened one's.
        var size: Double
    }

    /// Finds the lines in the finished image and compares them with the page
    /// as it was printed.
    func judge(_ image: CGImage, dpi: Double, side: Side = .right) -> Verdict? {
        guard let survey = StaffFinder.survey(image),
            let finder = StaffFinder(image, spacing: survey.spacing)
        else { return nil }
        var pairs: [(seen: Double, true: Double, isBar: Bool)] = []
        let found = finder.staves.sorted { $0.lines[0][($0.left + $0.right) / 2] < $1.lines[0][($1.left + $1.right) / 2] }
        guard found.count == staffCount else {
            return Verdict(staves: found.count, bars: 0, vertical: .nan, horizontal: .nan, worst: .nan, size: .nan)
        }
        let left = Double(found.map(\.left).min()!) / finder.scale
        let perMM = dpi / 25.4
        let start = side == .right ? Self.staffWidth.lowerBound : Self.pageWidth - Self.staffWidth.upperBound
        for (index, staff) in found.enumerated() {
            let sightings = finder.sightings(on: [staff])
            for sighting in sightings {
                if sighting.isBar {
                    let printed = barLines(onStaff: index)
                    let u = (sighting.x - left) / perMM + start
                    // Loosely matched, as the size isn't settled yet.
                    if let bar = printed.min(by: { abs($0 - u) < abs($1 - u) }), abs(bar - u) < 9 {
                        pairs.append((sighting.x / perMM, bar, true))
                    }
                } else {
                    pairs.append((sighting.y / perMM, staffTops[index] + 1.75 * Double(sighting.line), false))
                }
            }
        }
        // One size for both directions: a page squashed one way is wrong.
        func centred(_ isBar: Bool) -> [(Double, Double)] {
            let some = pairs.filter { $0.isBar == isBar }
            let n = Double(some.count)
            let a = some.reduce(0) { $0 + $1.seen } / n, b = some.reduce(0) { $0 + $1.true } / n
            return some.map { ($0.seen - a, $0.true - b) }
        }
        let across = centred(true), down = centred(false)
        let all = across + down
        let size = all.reduce(0) { $0 + $1.0 * $1.1 } / all.reduce(0) { $0 + $1.0 * $1.0 }
        func strays(_ some: [(Double, Double)]) -> [Double] { some.map { abs($0.0 * size - $0.1) } }
        func rms(_ values: [Double]) -> Double {
            (values.reduce(0) { $0 + $1 * $1 } / Double(max(1, values.count))).squareRoot()
        }
        return Verdict(
            staves: found.count, bars: across.count / 4, vertical: rms(strays(down)),
            horizontal: rms(strays(across)), worst: strays(all).max() ?? .nan, size: size)
    }
}

/// Always the same numbers, so a photo is always the same photo.
nonisolated struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

nonisolated extension SystemRandomNumberGenerator {
    static func seeded(_ seed: UInt64) -> SeededGenerator { SeededGenerator(state: seed) }
}
