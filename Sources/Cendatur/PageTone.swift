import Accelerate
import CoreGraphics
import Foundation

/// Makes a page what the Color and Contrast settings ask for. The scanner
/// only ever sends colour (docs/PROTOCOL.md §4.3), so grayscale and black &
/// white are made here — last in a page's processing, after it has been
/// straightened and read, which both go better with more to go on.
nonisolated enum PageTone {
    static func render(
        _ image: CGImage, as mode: ScanMode, contrast: ScanContrast, dpi: Int
    ) -> CGImage? {
        switch mode {
        case .color: stretched(image, by: contrast)
        case .gray: grayscale(image).flatMap { stretched($0, by: contrast) }
        // Already as far apart as tones go.
        case .lineart: grayscale(image).flatMap { blackAndWhite($0, dpi: dpi) }
        }
    }

    /// The darkest level the black point is allowed to reach: print that
    /// scans lighter than this is still pulled down to black, but nothing
    /// lighter than this is ever crushed.
    private static let deepestBlackPoint = 51

    /// Paper has to be this light, and this much of the page, before the
    /// page is treated as a document. A photograph that fills the sheet has
    /// no paper level to measure and is left as it is.
    private static let dimmestPaper = 180
    private static let leastPaperShare = 0.25

    /// Stretches the page's tones so its own paper goes to white and its
    /// print toward black. Every channel gets the same straight line, so
    /// colours keep their hue.
    private static func stretched(_ image: CGImage, by contrast: ScanContrast) -> CGImage? {
        guard let whiteShare = contrast.whiteShare else { return image }
        let width = image.width
        let height = image.height
        let isGray = image.colorSpace?.model == .monochrome
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * (isGray ? 1 : 4),
                space: isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: (isGray ? CGImageAlphaInfo.none : .noneSkipLast).rawValue),
            let data = context.data
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow

        // Lightness of every other pixel each way: plenty to find the
        // paper by, at a quarter of the work.
        var histogram = [Int](repeating: 0, count: 256)
        for y in stride(from: 0, to: height, by: 2) {
            let row = pixels + y * rowBytes
            if isGray {
                for x in stride(from: 0, to: width, by: 2) { histogram[Int(row[x])] += 1 }
            } else {
                for x in stride(from: 0, to: width, by: 2) {
                    let pixel = row + 4 * x
                    let light = (Int(pixel[0]) * 77 + Int(pixel[1]) * 150 + Int(pixel[2]) * 29) >> 8
                    histogram[light] += 1
                }
            }
        }
        guard let levels = levels(from: histogram, whiteShare: whiteShare) else { return image }

        let table = (0..<256).map { value -> UInt8 in
            let scaled = (value - levels.black) * 255 / (levels.white - levels.black)
            return UInt8(clamping: scaled)
        }
        var buffer = vImage_Buffer(
            data: data, height: vImagePixelCount(height), width: vImagePixelCount(width),
            rowBytes: rowBytes)
        let applied =
            isGray
            ? vImageTableLookUp_Planar8(&buffer, &buffer, table, vImage_Flags(kvImageNoFlags))
            : vImageTableLookUp_ARGB8888(
                &buffer, &buffer, table, table, table, nil, vImage_Flags(kvImageNoFlags))
        guard applied == kvImageNoError else { return nil }
        return context.makeImage()
    }

    /// The levels that become black and white, or nil for a page with no
    /// paper to measure them from.
    static func levels(
        from histogram: [Int], whiteShare: Double
    ) -> (black: Int, white: Int)? {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return nil }
        func count(around level: Int, within reach: Int) -> Int {
            histogram[max(0, level - reach)...min(255, level + reach)].reduce(0, +)
        }
        // The paper is the page's commonest lightness: the peak of the
        // histogram once smoothed, weighted toward the middle so a narrow
        // peak is found at its centre.
        func weight(around level: Int) -> Int {
            (-4...4).reduce(0) { sum, offset in
                let near = level + offset
                return (0..<256).contains(near) ? sum + histogram[near] * (5 - abs(offset)) : sum
            }
        }
        let weights = (0..<256).map(weight)
        guard let paper = weights.indices.max(by: { weights[$0] < weights[$1] }),
            paper >= dimmestPaper,
            Double(count(around: paper, within: 12)) >= leastPaperShare * Double(total)
        else { return nil }

        // Black is where the darkest half a percent of the page starts,
        // so a page that already reaches black isn't pushed past it.
        var seen = 0
        var darkest = 0
        for level in 0..<256 {
            seen += histogram[level]
            if seen * 200 >= total {
                darkest = level
                break
            }
        }
        let black = min(darkest, deepestBlackPoint)
        let white = Int((Double(paper) * whiteShare).rounded())
        return white > black ? (black, white) : nil
    }

    private static func grayscale(_ image: CGImage) -> CGImage? {
        guard
            let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// One bit a pixel. Each pixel is judged against the paper around it
    /// rather than one level for the whole page, so a shadow along a fold,
    /// a tinted form or uneven lighting stays white while the print on it
    /// stays black.
    private static func blackAndWhite(_ gray: CGImage, dpi: Int) -> CGImage? {
        let width = gray.width
        let height = gray.height
        guard let source = gray.dataProvider?.data, gray.bitsPerPixel == 8,
            let bytes = CFDataGetBytePtr(source)
        else { return nil }

        // The surroundings: the average over about an eighth of an inch.
        let side = max(3, (dpi / 8) | 1)
        var average = [UInt8](repeating: 0, count: width * height)
        let averaged = average.withUnsafeMutableBytes { raw -> vImage_Error in
            var input = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: bytes),
                height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: gray.bytesPerRow)
            var output = vImage_Buffer(
                data: raw.baseAddress, height: vImagePixelCount(height),
                width: vImagePixelCount(width), rowBytes: width)
            return vImageBoxConvolve_Planar8(
                &input, &output, nil, 0, 0, UInt32(side), UInt32(side), 0,
                vImage_Flags(kvImageEdgeExtend))
        }
        guard averaged == kvImageNoError else { return nil }

        // Ink: clearly darker than its surroundings, or dark outright — the
        // second keeps the middle of a large black area from washing out to
        // its own average. 1 is white, as DeviceGray reads one bit.
        let rowBytes = (width + 7) / 8
        var packed = [UInt8](repeating: 0xFF, count: rowBytes * height)
        average.withUnsafeBufferPointer { average in
            packed.withUnsafeMutableBufferPointer { packed in
                for y in 0..<height {
                    let row = bytes + y * gray.bytesPerRow
                    let surroundings = average.baseAddress! + y * width
                    let out = packed.baseAddress! + y * rowBytes
                    for x in 0..<width {
                        let value = Int(row[x])
                        if value * 100 < Int(surroundings[x]) * 85 || value < 96 {
                            out[x >> 3] &= ~(0x80 >> UInt8(x & 7))
                        }
                    }
                }
            }
        }
        return oneBitImage(packed, width: width, height: height)
    }

    /// A black-and-white page back at one bit a pixel after a step that
    /// works in 8-bit gray and keeps it black and white, such as turning it.
    /// Kept that way, the PDF stores it losslessly instead of as JPEG.
    static func repacked(_ gray: CGImage) -> CGImage? {
        let width = gray.width
        let height = gray.height
        guard gray.bitsPerPixel == 8, gray.colorSpace?.model == .monochrome,
            let source = gray.dataProvider?.data, let bytes = CFDataGetBytePtr(source)
        else { return nil }
        let rowBytes = (width + 7) / 8
        var packed = [UInt8](repeating: 0xFF, count: rowBytes * height)
        packed.withUnsafeMutableBufferPointer { packed in
            for y in 0..<height {
                let row = bytes + y * gray.bytesPerRow
                let out = packed.baseAddress! + y * rowBytes
                for x in 0..<width where row[x] < 128 {
                    out[x >> 3] &= ~(0x80 >> UInt8(x & 7))
                }
            }
        }
        return oneBitImage(packed, width: width, height: height)
    }

    /// Rows of packed bits, most significant first; 1 is white, as
    /// DeviceGray reads one bit.
    private static func oneBitImage(_ packed: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(packed) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
            bytesPerRow: (width + 7) / 8, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)
    }
}
