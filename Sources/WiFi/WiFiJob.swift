import CoreGraphics
import Foundation
import ImageIO

/// What a scan job over Wi-Fi sends, by model (docs/PROTOCOL.md §8.7, §8.8).
nonisolated struct WiFiJob {
    let model: WiFiModel
    /// The sheet is in the iX1300's front slot rather than its feeder.
    var isFrontSlot = false
    /// The resolution the scanner is asked for.
    let scannerDPI: Int
    /// The resolution pages are delivered at.
    let pageDPI: Int
    let paperSize: PaperSize

    init(model: WiFiModel, settings: ScanSettings) {
        self.model = model
        pageDPI = settings.resolution
        // Over Wi-Fi there is no 400 dpi: scan finer and scale down.
        scannerDPI = [150, 200, 300, 600].first { $0 >= settings.resolution } ?? 600
        paperSize = settings.paperSize
    }

    // MARK: - Commands

    static let startJob: [UInt8] = [0xD5, 0, 0, 0, 0x08, 0x08]
    static let cancelRead: [UInt8] = [0xD8, 0, 0, 0, 0, 0]
    static let setWindow: [UInt8] = [0xE9, 0, 0, 0, 0, 0, 0, 0x20, 0, 0]
    static let setParameters: [UInt8] = [0xD4, 0, 0, 0, 0x50, 0]
    static let feedSheet: [UInt8] = [0xE0, 0, 0, 0, 0, 0]
    static let endJob: [UInt8] = [0xD6, 0, 0, 0, 0, 0]
    static let registerHost: [UInt8] = [0xDC, 0, 0, 0, 0, 0x10, 0, 0x02]

    static let readLength = 0x30_0000

    /// A side's number has to fit a byte, so a longer stack takes several jobs.
    static let sheetLimit = 120

    func readImage(_ window: ScannerCommands.Window, side: Int, part: Int) -> [UInt8] {
        let length = Self.readLength
        return [
            0x28, 0, 0, model == .iX500 ? 0x02 : 0x00, 0, window.rawValue,
            UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF),
            0, UInt8(side & 0xFF), UInt8(part & 0xFF),
        ]
    }

    static func readPixelSize(_ window: ScannerCommands.Window, side: Int) -> [UInt8] {
        [0x28, 0, 0x80, 0, 0, window.rawValue, 0, 0, 0x20, 0, UInt8(side & 0xFF), 0]
    }

    // MARK: - Settings

    /// Width and length in 1/1200 inch, as ScanSnap Home asks for them.
    private var windowUnits: (width: UInt32, length: UInt32) {
        switch (model, paperSize) {
        // Only the automatic length is tested on the iX1300, so a fixed size
        // is cropped out of that (`fitted`).
        case (.iX1300, _): (0x2880, 0xA543)
        case (.iX500, .auto): (0x28D0, 0x44DC)
        case (.iX500, .letter): (0x27D8, 0x3390)
        case (.iX500, .a4): (0x26C1, 0x36D0)
        case (.iX500, .legal): (0x27D8, 0x41A0)
        }
    }

    var windowBlock: Data {
        let window = windowUnits
        var block = Data(count: 32)
        block.put(UInt16(scannerDPI), at: 0)
        block.put(UInt16(scannerDPI), at: 2)
        block.put(window.width, at: 4)
        switch model {
        case .iX500: block.put(window.length, at: 8)
        case .iX1300: block.put(UInt32(isFrontSlot ? 0x4410 : 0x4350), at: 8)
        }
        block[12] = 0x05
        return block
    }

    var parameterBlock: Data {
        let window = windowUnits
        var block = Data(count: 80)
        block[1] = isFrontSlot ? 0x06 : 0x03
        let findsLength: UInt8 = model == .iX1300 || paperSize == .auto ? 1 : 0
        block[2] = findsLength
        block[3] = findsLength
        // Double-feed detection; the front slot takes one sheet at a time.
        block[4] = isFrontSlot ? 0 : model == .iX500 ? 0xD0 : 0x88
        block[6] = 0xC1
        for index in 7...12 { block[index] = 0x80 }
        if model == .iX500 {
            if scannerDPI == 300 { block[10] = 0x90 }
            if scannerDPI == 600 { block[13] = 0x80 }
        }
        block[31] = 0x30

        block[33] = 0x10
        block.put(UInt16(scannerDPI), at: 34)
        block.put(UInt16(scannerDPI), at: 36)
        block[38] = 0x05
        block[39] = model == .iX1300 && scannerDPI == 300 ? 0x82 : 0x81
        block[40] =
            switch scannerDPI {
            case 300: model == .iX500 ? 0x00 : 0x0D
            case 600: 0x0A
            default: 0x05
            }
        block.put(window.width, at: 42)
        block.put(window.length, at: 46)
        block[50] = 0x04
        if model == .iX1300 { block[62] = 0x01 }
        return block
    }

    // MARK: - Pages

    /// The sheet's length in lines, from the pixel-size reply.
    static func sheetLines(from reply: Data) -> Int? {
        // The iX1300 sometimes puts the two bytes an image read starts with
        // in front of this one too.
        for offset in [0, 2] {
            guard let width = reply.uint32(at: offset), let height = reply.uint32(at: offset + 4),
                let lines = reply.uint32(at: offset + 12),
                (1...20_000).contains(width), lines > 0, lines <= height, height <= 0xFFFF
            else { continue }
            return Int(lines)
        }
        return nil
    }

    /// The page in a side's JPEG, cut to the sheet and at the resolution
    /// asked for.
    func page(from jpeg: Data, sheetLines: Int?) -> CGImage? {
        let trimmed = sheetLines.map { Self.trimmed(jpeg, toLines: $0) } ?? jpeg
        // Decoded whenever it's drawn rather than kept decoded: a phone holds
        // a stack of these as JPEGs, not as tens of megabytes each.
        guard let source = CGImageSourceCreateWithData(trimmed as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return scaled(fitted(image))
    }

    /// Writes the sheet's length into the JPEG's frame header. The scanner
    /// pads a page to the length of its window; the padding stays in the data
    /// and decoders stop short of it. A JPEG no longer than that is left alone.
    static func trimmed(_ jpeg: Data, toLines lines: Int) -> Data {
        var data = Data(jpeg)
        guard (1...0xFFFF).contains(lines), data.uint16(at: 0) == 0xFFD8 else { return data }
        var offset = 2
        while let marker = data.uint16(at: offset), marker >> 8 == 0xFF,
            let length = data.uint16(at: offset + 2) {
            switch marker {
            case 0xFFC0, 0xFFC1, 0xFFC2:  // start of frame
                if let height = data.uint16(at: offset + 5), Int(height) > lines {
                    data.put(UInt16(lines), at: offset + 5)
                }
                return data
            case 0xFFDA:  // start of scan: the header is over
                return data
            default:
                offset += 2 + Int(length)
            }
        }
        return data
    }

    /// Cuts an iX1300 page, always scanned full width, to a fixed paper size:
    /// paper is centered between the guides, and its leading edge comes first.
    private func fitted(_ image: CGImage) -> CGImage {
        guard model == .iX1300, paperSize != .auto else { return image }
        let paper = paperSize.geometryUnits
        let width = min(image.width, paper.width * scannerDPI / 1200)
        let height = min(image.height, paper.length * scannerDPI / 1200)
        guard width < image.width || height < image.height else { return image }
        return image.cropping(
            to: CGRect(x: (image.width - width) / 2, y: 0, width: width, height: height)) ?? image
    }

    private func scaled(_ image: CGImage) -> CGImage? {
        guard pageDPI != scannerDPI else { return image }
        let width = image.width * pageDPI / scannerDPI
        let height = image.height * pageDPI / scannerDPI
        guard width > 0, height > 0,
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
