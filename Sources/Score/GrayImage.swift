import CoreGraphics
import Foundation

/// A photo's brightness, one byte a pixel, rows from the top.
nonisolated struct GrayImage {
    let width: Int
    let height: Int
    private(set) var pixels: [UInt8]

    /// - Parameter scale: how much larger or smaller than the image.
    init?(_ image: CGImage, scale: Double) {
        width = Int((Double(image.width) * scale).rounded())
        height = Int((Double(image.height) * scale).rounded())
        pixels = [UInt8](repeating: 255, count: max(0, width * height))
        let (width, height) = (width, height)
        guard width > 0, height > 0 else { return nil }
        let isDrawn = pixels.withUnsafeMutableBytes { raw in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
    }

    private init(width: Int, height: Int, pixels: [UInt8]) {
        (self.width, self.height, self.pixels) = (width, height, pixels)
    }

    subscript(x: Int, y: Int) -> Int { Int(pixels[y * width + x]) }

    var turnedClockwise: GrayImage {
        var turned = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<height {
            for x in 0..<width { turned[x * height + height - 1 - y] = pixels[y * width + x] }
        }
        return GrayImage(width: height, height: width, pixels: turned)
    }
}
