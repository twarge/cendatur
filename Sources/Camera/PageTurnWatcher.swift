import CoreGraphics
import Foundation

/// Tells from a camera's preview when a page has been turned and the book has
/// come to rest, which is when to photograph it.
nonisolated struct PageTurnWatcher {
    private static let width = 96
    private static let height = 72

    /// Brightness out of 255, averaged over the picture. A resting book
    /// flickers by well under one; a hand crossing it changes it by many.
    private static let stirring = 5.0
    private static let resting = 1.6
    /// How much of the page's print has to be different for it to be another
    /// page, rather than the same one after a hand went by.
    private static let changed = 2.2
    private static let patience = 0.9

    private var previous: [Float] = []
    private var photographed: [Float] = []
    private var restingSince: TimeInterval?
    /// True from the start, so that the book's first page is photographed.
    private var hasStirred = true

    /// - Returns: true when it's time to take the picture.
    mutating func see(_ frame: CGImage, at time: TimeInterval) -> Bool {
        guard let picture = Self.reduced(frame) else { return false }
        defer { previous = picture }
        guard previous.count == picture.count else { return false }
        let motion = Self.difference(previous, picture)
        if motion > Self.stirring { hasStirred = true }
        guard motion < Self.resting else {
            restingSince = nil
            return false
        }
        let since = restingSince ?? time
        restingSince = since
        guard hasStirred, time - since >= Self.patience else { return false }
        hasStirred = false
        let isNew =
            photographed.isEmpty || Self.difference(photographed, picture) > Self.changed
        if isNew { photographed = picture }
        return isNew
    }

    /// A picture was taken by hand: what's there now has been photographed.
    mutating func notePhotograph() {
        photographed = previous
        hasStirred = false
    }

    private static func reduced(_ frame: CGImage) -> [Float]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let isDrawn = pixels.withUnsafeMutableBytes { raw in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        // Leaves out the camera's exposure adjusting itself.
        let mean = Float(pixels.reduce(0) { $0 + Int($1) }) / Float(pixels.count)
        let gain = 128 / max(mean, 8)
        return pixels.map { Float($0) * gain }
    }

    private static func difference(_ a: [Float], _ b: [Float]) -> Double {
        var sum: Float = 0
        for i in a.indices { sum += abs(a[i] - b[i]) }
        return Double(sum) / Double(a.count)
    }
}
