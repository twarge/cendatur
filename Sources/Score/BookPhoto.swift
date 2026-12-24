import CoreGraphics
import Foundation
import ImageIO

/// A photo of a book, whichever way up it was taken.
nonisolated struct BookPhoto {
    enum Source {
        case file(URL)
        case data(Data)
    }

    let image: CGImage
    /// The lens's, as for 35 mm film; nil if the camera didn't say.
    let focalLength: Double?

    init(image: CGImage, focalLength: Double? = nil) {
        self.image = image
        self.focalLength = focalLength
    }

    init?(_ source: Source) {
        guard
            let source = Self.imageSource(source),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let properties =
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let quarterTurns: [Int: Int] = [3: 180, 4: 180, 5: 90, 6: 90, 7: 270, 8: 270]
        let turn = (properties[kCGImagePropertyOrientation] as? Int).flatMap { quarterTurns[$0] }
        guard let upright = image.rotated(byDegreesClockwise: turn ?? 0) else { return nil }
        self.image = upright
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let focalLength = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double
        // Some cameras write 0 for "don't know".
        self.focalLength = focalLength.flatMap { $0 > 5 ? $0 : nil }
    }

    /// Small and quick, to stand in for the page while it's worked on.
    static func thumbnail(of source: Source) -> CGImage? {
        guard let source = imageSource(source) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func imageSource(_ source: Source) -> CGImageSource? {
        switch source {
        case .data(let data):
            return CGImageSourceCreateWithData(data as CFData, nil)
        case .file(let url):
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            // Read whole now, as the file may not stay open to us.
            guard let data = try? Data(contentsOf: url) else { return nil }
            return CGImageSourceCreateWithData(data as CFData, nil)
        }
    }
}

nonisolated extension BookPhoto {
    /// What a photo turned into.
    struct Outcome {
        var pages: [ScannedPage]
        /// False when there were too few staves to go by, and the one page is
        /// the photo as it was taken.
        var isFlattened: Bool
    }

    /// The pages in the photo, flat and finished as the settings ask.
    func pages(settings: ScanSettings) async -> Outcome {
        var flat = ScoreFlattener.pages(in: image, focalLength: focalLength)
        let isFlattened = !flat.isEmpty
        if flat.isEmpty {
            flat = [await unflattened(settings: settings)]
        } else if settings.autoRotate {
            // Level staves look the same upside down; only the words tell. A
            // spread upside down also has its pages the wrong way round.
            var isUpsideDown = false
            for page in flat where !isUpsideDown {
                isUpsideDown = await OrientationDetector.rotationToUpright(
                    for: page.image, besides: page.staves) == 180
            }
            if isUpsideDown {
                flat = flat.reversed().map { page in
                    ScoreFlattener.Page(
                        image: page.image.rotated(byDegreesClockwise: 180) ?? page.image,
                        dpi: page.dpi, hasFullHeight: page.hasFullHeight, error: page.error,
                        staves: page.staves.map {
                            CGRect(
                                x: 1 - $0.maxX, y: 1 - $0.maxY, width: $0.width, height: $0.height)
                        })
                }
            }
        }
        var pages: [ScannedPage] = []
        for page in flat { pages.append(await finished(page, settings: settings)) }
        return Outcome(pages: pages, isFlattened: isFlattened)
    }

    /// The photo itself, for a cover or a page of words.
    private func unflattened(settings: ScanSettings) async -> ScoreFlattener.Page {
        var upright = image
        if settings.autoRotate {
            let turn = await OrientationDetector.rotationToUpright(for: upright)
            upright = upright.rotated(byDegreesClockwise: turn) ?? upright
        }
        if settings.deskew,
            let angle = await OrientationDetector.skewCorrectionDegrees(for: upright),
            let straight = upright.rotatedBySmallAngle(degreesClockwise: angle) {
            upright = straight
        }
        let height = settings.bookPaper.millimeters?.height ?? 297
        return ScoreFlattener.Page(
            image: upright, dpi: Double(upright.height) / height * 25.4, hasFullHeight: false,
            error: .infinity, staves: [])
    }

    private func finished(_ flat: ScoreFlattener.Page, settings: ScanSettings) async -> ScannedPage {
        var dpi = flat.dpi
        var size: CGSize?
        if let paper = settings.bookPaper.millimeters, flat.hasFullHeight {
            dpi = Double(flat.image.height) / (paper.height - 2 * ScoreFlattener.edgeTrim) * 25.4
            // Only a whole page is given the paper's size: one that runs out of
            // the photo at the side keeps to what there is of it.
            let width = Double(flat.image.width) / dpi * 25.4
            if abs(width - paper.width) < 0.06 * paper.width {
                size = CGSize(width: paper.width, height: paper.height)
            }
        }
        let resolution = max(36, Int(dpi.rounded()))
        let text = settings.searchableText ? await TextLayer.recognize(in: flat.image, besides: flat.staves) : []
        let image =
            PageTone.render(
                flat.image, as: settings.mode, contrast: settings.contrast, dpi: resolution)
            ?? flat.image
        var page = ScannedPage(image: image.forKeeping, dpi: resolution)
        page.textLines = text
        page.staves = flat.staves
        page.snappedSizeMM = size
        page.snappedSizeName = size == nil ? nil : settings.bookPaper.rawValue
        return page
    }
}
