import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Cendatur

/// Each photo is of a page whose every line's true place is known; what's
/// checked is where those lines are in the finished image.
struct ScoreFlattenerTests {
    private func focalLength(_ photo: ScorePhoto) -> Double {
        photo.focal * 43.27 / hypot(Double(photo.width), Double(photo.height))
    }

    /// Every staff and bar line found, and none out of place by more than
    /// this many millimetres.
    private func expectFlat(
        _ page: ScoreFlattener.Page, of photo: ScorePhoto, side: ScorePhoto.Side = .right,
        within tolerance: Double, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let verdict = try #require(
            photo.judge(page.image, dpi: page.dpi, side: side), sourceLocation: sourceLocation)
        #expect(verdict.staves == photo.staffCount, sourceLocation: sourceLocation)
        #expect(verdict.bars >= photo.staffCount * 9 / 2, sourceLocation: sourceLocation)
        #expect(verdict.vertical < tolerance / 3, sourceLocation: sourceLocation)
        #expect(verdict.horizontal < tolerance / 3, sourceLocation: sourceLocation)
        #expect(verdict.worst < tolerance, sourceLocation: sourceLocation)
        // The made-up staves are of ordinary size, so the scale is known too.
        #expect(abs(verdict.size - 1) < 0.01, sourceLocation: sourceLocation)
    }

    @Test func aBentPageComesOutFlat() throws {
        let photo = ScorePhoto()
        let pages = ScoreFlattener.pages(in: photo.render(), focalLength: focalLength(photo))
        try #require(pages.count == 1)
        try expectFlat(pages[0], of: photo, within: 0.15)
        // Cut out along the paper's edges.
        #expect(pages[0].hasFullHeight)
        let height = Double(pages[0].image.height) / pages[0].dpi * 25.4
        #expect(abs(height - ScorePhoto.pageHeight) < 3)
    }

    /// The camera tilted and turned, the page bent at an angle to its spine
    /// and rippled besides.
    @Test func soDoesOneSeenFromAnAwkwardAngle() throws {
        var photo = ScorePhoto()
        photo.tilt = 0.12
        photo.roll = 0.05
        photo.skew = 0.02
        photo.cockle = 0.15
        let pages = ScoreFlattener.pages(in: photo.render(), focalLength: focalLength(photo))
        try #require(pages.count == 1)
        try expectFlat(pages[0], of: photo, within: 0.35)
    }

    @Test func aSpreadGivesTwoPagesLeftFirst() throws {
        var photo = ScorePhoto()
        photo.sides = [.left, .right]
        photo.width = 3200
        photo.cameraX = 0
        photo.focal = 2800
        let pages = ScoreFlattener.pages(in: photo.render(), focalLength: focalLength(photo))
        try #require(pages.count == 2)
        try expectFlat(pages[0], of: photo, side: .left, within: 0.2)
        try expectFlat(pages[1], of: photo, side: .right, within: 0.2)
    }

    /// Without the lens's focal length it has to be worked out as well, which
    /// a single page does less surely.
    @Test func anUnknownLensIsWorkedOut() throws {
        var photo = ScorePhoto()
        photo.focal = 2080
        photo.cameraHeight = 300
        photo.tilt = 0.1
        let pages = ScoreFlattener.pages(in: photo.render(), focalLength: nil)
        try #require(pages.count == 1)
        try expectFlat(pages[0], of: photo, within: 0.6)
    }

    @Test func aSidewaysPhotoIsTurned() throws {
        let photo = ScorePhoto()
        let sideways = try #require(photo.render().rotated(byDegreesClockwise: 270))
        let pages = ScoreFlattener.pages(in: sideways, focalLength: focalLength(photo))
        try #require(pages.count == 1)
        #expect(pages[0].image.height > pages[0].image.width)
        try expectFlat(pages[0], of: photo, within: 0.15)
    }

    @Test func aPhotoWithNoStavesIsLeftAlone() {
        var photo = ScorePhoto()
        photo.staffCount = 0
        photo.width = 900
        photo.height = 1200
        photo.focal = 1500
        #expect(ScoreFlattener.pages(in: photo.render(), focalLength: nil).isEmpty)
    }
}

@MainActor
struct BookPhotoTests {
    private func file(_ image: CGImage, orientation: Int = 1, focalLength: Double? = nil) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil)!
        var exif: [CFString: Any] = [:]
        if let focalLength { exif[kCGImagePropertyExifFocalLenIn35mmFilm] = Int(focalLength) }
        CGImageDestinationAddImage(
            destination, image,
            [
                kCGImagePropertyOrientation: orientation,
                kCGImagePropertyExifDictionary: exif,
            ] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private var blank: ScorePhoto {
        var photo = ScorePhoto()
        photo.staffCount = 0
        photo.width = 300
        photo.height = 400
        photo.focal = 500
        return photo
    }

    @Test func aPhotoIsTurnedAsItsFileSays() throws {
        let photo = try #require(
            BookPhoto(.data(file(blank.render(), orientation: 6, focalLength: 35))))
        #expect(photo.image.width == 400)
        #expect(photo.image.height == 300)
        #expect(photo.focalLength == 35)
        #expect(BookPhoto(.data(file(blank.render())))?.focalLength == nil)
        #expect(BookPhoto(.data(Data([1, 2, 3]))) == nil)
    }

    /// The book's own size settles the scale, which its staves only suggest.
    @Test func theChosenPaperSetsTheSize() async throws {
        let photo = ScorePhoto()
        var settings = ScanSettings()
        settings.bookPaper = .nineByTwelve
        settings.autoRotate = false
        settings.searchableText = false
        let outcome = await BookPhoto(
            image: photo.render(), focalLength: photo.focal * 43.27 / 3000
        ).pages(settings: settings)
        #expect(outcome.isFlattened)
        let page = try #require(outcome.pages.first)
        #expect(page.snappedSizeName == "9 × 12 in")
        #expect(abs(page.sizeInPoints.width - 648) < 0.5)
        #expect(abs(page.sizeInPoints.height - 864) < 0.5)
        #expect(abs(page.naturalSizeInPoints.height - 864) < 8)
    }

    /// A row of note heads passes for a row of letters, and as well upside
    /// down as not.
    @Test func notesAreNotTakenForWords() async throws {
        let photo = ScorePhoto()
        let outcome = await BookPhoto(
            image: photo.render(), focalLength: photo.focal * 43.27 / 3000
        ).pages(settings: ScanSettings())
        let page = try #require(outcome.pages.first)
        #expect(page.textLines.map(\.text) == [])
        #expect(page.staves.count == photo.staffCount)
        // Turned, the page still knows where its music is.
        let turned = try #require(page.rotated(clockwise: true)?.rotated(clockwise: false))
        for (a, b) in zip(page.staves, turned.staves) { #expect(abs(a.minY - b.minY) < 1e-9) }
        let verdict = try #require(photo.judge(page.image, dpi: Double(page.dpi)))
        #expect(verdict.horizontal < 0.1)
    }

    @Test(.needsTextRecognition) func theWordsTellWhichWayUpThePageGoes() async throws {
        var photo = ScorePhoto()
        photo.heading = ["Sonata in D Major", "for Violin and Piano"]
        let upsideDown = try #require(photo.render().rotated(byDegreesClockwise: 180))
        let outcome = await BookPhoto(
            image: upsideDown, focalLength: photo.focal * 43.27 / 3000
        ).pages(settings: ScanSettings())
        let page = try #require(outcome.pages.first)
        #expect(page.textLines.count == 2)
        #expect(page.textLines.contains { $0.text.contains("Sonata") })
        let verdict = try #require(photo.judge(page.image, dpi: Double(page.dpi)))
        #expect(verdict.horizontal < 0.1)
    }

    @Test func aPageOfWordsIsKeptAsPhotographed() async {
        var settings = ScanSettings()
        settings.autoRotate = false
        settings.deskew = false
        settings.searchableText = false
        let outcome = await BookPhoto(image: blank.render()).pages(settings: settings)
        #expect(!outcome.isFlattened)
        #expect(outcome.pages.count == 1)
        #expect(outcome.pages.first?.image.width == 300)
    }

    @Test func bookPaperSurvivesSaving() throws {
        var settings = ScanSettings()
        settings.bookPaper = .octavo
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(ScanSettings.self, from: data).bookPaper == .octavo)
    }
}
