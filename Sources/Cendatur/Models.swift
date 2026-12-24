import AppIntents
import CoreGraphics
import Foundation
import Synchronization

#if os(macOS)
import AppKit
#endif

nonisolated enum ScanSource: String, CaseIterable, Identifiable {
    case duplex = "ADF Duplex"
    case front = "ADF Front"
    case back = "ADF Back"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .duplex: "Both sides"
        case .front: "Front side"
        case .back: "Back side"
        }
    }
}

nonisolated enum ScanMode: String, CaseIterable, Identifiable {
    case color = "Color"
    case gray = "Gray"
    case lineart = "Lineart"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .color: "Color"
        case .gray: "Grayscale"
        case .lineart: "Black & White"
        }
    }
}

/// How far a colour or grayscale page's tones are stretched: paper toward
/// white, print toward black. Black & white pages have no tones to stretch.
nonisolated enum ScanContrast: String, CaseIterable, Identifiable {
    case none = "None"
    case mild = "Mild"
    case strong = "Strong"

    var id: String { rawValue }

    /// Where white lands, as a share of the page's own paper level. Mild
    /// sits just under the paper, so the sheet and the shadows along its
    /// folds go white; strong sits low enough to take most of the
    /// show-through from the other side with them, at the cost of anything
    /// else that pale — pencil, a highlighter stroke, a faint stamp.
    var whiteShare: Double? {
        switch self {
        case .none: nil
        case .mild: 0.975
        case .strong: 0.91
        }
    }

    var label: String {
        switch self {
        case .none: "None — pages are kept as the scanner saw them"
        case .mild: "Mild — whitens the paper and darkens the print"
        case .strong: "Strong — also clears most show-through, and anything else that pale"
        }
    }
}

nonisolated enum PaperSize: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case letter = "Letter"
    case a4 = "A4"
    case legal = "Legal"

    var id: String { rawValue }

    /// Scan-area width and height in millimeters. Values are clamped to the
    /// scanner's maximum scan width (215.872 mm). Auto acquires oversized —
    /// full width, generous length — and relies on hardware length detection
    /// plus content-bounds cropping to find the real page.
    var millimeters: (width: Double, height: Double) {
        switch self {
        // Auto: the backend's maximum length — hardware length detection
        // ends the frame at the paper's real edge, so requesting the
        // maximum costs nothing and long receipts fit.
        case .auto: (215.872, 876.0)
        case .letter: (215.872, 279.4)
        case .a4: (210.0, 297.0)
        case .legal: (215.872, 355.6)
        }
    }

    /// Exact dimensions in the scanner's 1/1200-inch geometry units. Derived
    /// from the nominal paper size rather than the millimetre values above,
    /// which SANE clamps to the scanner's maximum width (215.872 mm) and so
    /// land a unit short of a true 8.5 inches.
    var geometryUnits: (width: Int, length: Int) {
        switch self {
        case .auto: (10200, 41400)  // 8.5 in wide, 34.5 in max length
        case .letter: (10200, 13200)  // 8.5 x 11 in
        case .a4: (9921, 14031)  // 210 x 297 mm
        case .legal: (10200, 16800)  // 8.5 x 14 in
        }
    }
}

/// The size of the book's pages, which a photo can't tell: only how large the
/// staves are beside them.
nonisolated enum BookPaper: String, CaseIterable, Identifiable, Codable {
    case estimate = "Estimate"
    case nineByTwelve = "9 × 12 in"
    case letter = "Letter"
    case a4 = "A4"
    case b4 = "B4"
    case octavo = "Octavo"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .estimate: "Estimate from the staves"
        case .nineByTwelve, .letter, .a4, .b4: rawValue
        case .octavo: "Octavo (6¾ × 10½ in)"
        }
    }

    var millimeters: (width: Double, height: Double)? {
        switch self {
        case .estimate: nil
        case .nineByTwelve: (228.6, 304.8)
        case .letter: (215.9, 279.4)
        case .a4: (210, 297)
        case .b4: (250, 353)
        case .octavo: (171.5, 266.7)
        }
    }
}

/// How hard the PDF squeezes its page images.
///
/// Measured on a 300 dpi colour page: stored losslessly it costs about
/// 12.6 MB, so a ten-page duplex batch runs past 100 MB. The lossy levels are
/// JPEG, which the PDF carries directly. JPEG 2000 was measured too — about
/// 0.5–1 dB better at the same size, but 25–50× slower to encode and less
/// widely readable, so it isn't offered.
nonisolated enum PDFCompression: String, CaseIterable, Identifiable {
    case none = "None"
    case light = "Light"
    case medium = "Medium"
    case maximum = "Maximum"

    var id: String { rawValue }

    /// nil keeps the page lossless.
    var jpegQuality: Double? {
        switch self {
        case .none: nil
        case .light: 0.85
        case .medium: 0.6
        case .maximum: 0.4
        }
    }

    /// Rough cost of one 300 dpi colour page, from measurements on a real
    /// scan — enough to choose by, not a promise.
    var label: String {
        switch self {
        case .none: "None — about 12 MB a page, nothing discarded"
        case .light: "Light — about 2.5 MB a page"
        case .medium: "Medium — about 1 MB a page"
        case .maximum: "Maximum — about 0.5 MB a page, softer text"
        }
    }
}

nonisolated struct ScanSettings: Codable {
    var source: ScanSource = .duplex
    var mode: ScanMode = .color
    var contrast: ScanContrast = .mild
    var resolution: Int = 300
    var paperSize: PaperSize = .letter
    var deskew: Bool = true
    /// Crop each page to the sheet when a fixed paper size is chosen, for
    /// paper smaller than that size. Auto always crops.
    var autocrop: Bool = false
    /// Leave blank pages out of the PDF — chiefly the empty backs a duplex
    /// scan of single-sided paper produces. They can be put back.
    var skipBlankPages: Bool = true
    var autoRotate: Bool = true
    var hardwareButton: Bool = true
    /// The scanner to use over Wi-Fi while none is plugged in.
    var wifiScanner: SavedWiFiScanner?
    /// Hear the Scan button over Wi-Fi too. Off unless asked for: the scanner
    /// has to be kept reserved for it, which shuts out every other device.
    var wifiButton: Bool = false
    /// Downloads works sandboxed without a grant (downloads entitlement),
    /// so it's a safe default even if the first-run prompt is dismissed.
    var destinationPath: String = "~/Downloads"
    /// Save into the app's own iCloud Drive folder while no folder has been
    /// chosen and iCloud is available; `destinationPath` is the fallback.
    /// On for new installs only — settings stored before this existed keep
    /// saving where they did.
    var prefersICloud: Bool = true
    /// Security-scoped bookmark for a user-chosen folder outside the sandbox
    /// container. Typed paths can't confer sandbox access; the picker can.
    var destinationBookmark: Data?
    /// The first-run folder prompt has been shown.
    var promptedForFolder: Bool = false
    var appendScans: Bool = true
    /// Name new scans after their contents, using the on-device model.
    var suggestNames: Bool = true
    var compression: PDFCompression = .medium
    /// Write the recognized text into the PDF so scans are searchable.
    var searchableText: Bool = true
    /// The size of a photographed book's pages.
    var bookPaper: BookPaper = .estimate
    var menuBarOnly: Bool = false
    var launchAtLogin: Bool = false

    static let resolutions = [150, 200, 300, 400, 600]

    var destinationURL: URL {
        if let destinationBookmark,
            let url = DestinationAccess.shared.resolve(bookmark: destinationBookmark) {
            return url
        }
        if prefersICloud, let url = ICloudFolder.shared.url { return url }
        #if os(macOS)
        return URL(
            fileURLWithPath: (destinationPath as NSString).expandingTildeInPath,
            isDirectory: true)
        #else
        return .documentsDirectory
        #endif
    }

    /// Scans are landing in the app's iCloud Drive folder, whether by
    /// default or because that folder was picked.
    var savesToICloud: Bool {
        guard let cloud = ICloudFolder.shared.url else { return false }
        return destinationURL.standardizedFileURL.path == cloud.standardizedFileURL.path
    }

    /// The destination as shown to the user.
    var destinationDisplay: String {
        #if os(macOS)
        savesToICloud ? ICloudFolder.displayName : destinationPath
        #else
        savesToICloud ? ICloudFolder.displayName : "On this device ▸ Cendatur"
        #endif
    }

    init() {}

    // Tolerate missing keys so adding fields never resets stored settings.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ScanSettings()
        source = try c.decodeIfPresent(ScanSource.self, forKey: .source) ?? defaults.source
        mode = try c.decodeIfPresent(ScanMode.self, forKey: .mode) ?? defaults.mode
        contrast =
            try c.decodeIfPresent(ScanContrast.self, forKey: .contrast) ?? defaults.contrast
        resolution = try c.decodeIfPresent(Int.self, forKey: .resolution) ?? defaults.resolution
        paperSize = try c.decodeIfPresent(PaperSize.self, forKey: .paperSize) ?? defaults.paperSize
        deskew = try c.decodeIfPresent(Bool.self, forKey: .deskew) ?? defaults.deskew
        autocrop = try c.decodeIfPresent(Bool.self, forKey: .autocrop) ?? defaults.autocrop
        skipBlankPages =
            try c.decodeIfPresent(Bool.self, forKey: .skipBlankPages) ?? defaults.skipBlankPages
        autoRotate = try c.decodeIfPresent(Bool.self, forKey: .autoRotate) ?? defaults.autoRotate
        hardwareButton =
            try c.decodeIfPresent(Bool.self, forKey: .hardwareButton) ?? defaults.hardwareButton
        // A scanner that can't be read back is one to set up again, not a
        // reason to lose every other setting.
        wifiScanner = try? c.decodeIfPresent(SavedWiFiScanner.self, forKey: .wifiScanner)
        wifiButton = try c.decodeIfPresent(Bool.self, forKey: .wifiButton) ?? defaults.wifiButton
        destinationPath =
            try c.decodeIfPresent(String.self, forKey: .destinationPath)
            ?? defaults.destinationPath
        appendScans =
            try c.decodeIfPresent(Bool.self, forKey: .appendScans) ?? defaults.appendScans
        suggestNames =
            try c.decodeIfPresent(Bool.self, forKey: .suggestNames) ?? defaults.suggestNames
        compression =
            try c.decodeIfPresent(PDFCompression.self, forKey: .compression) ?? defaults.compression
        searchableText =
            try c.decodeIfPresent(Bool.self, forKey: .searchableText) ?? defaults.searchableText
        bookPaper = try c.decodeIfPresent(BookPaper.self, forKey: .bookPaper) ?? defaults.bookPaper
        menuBarOnly =
            try c.decodeIfPresent(Bool.self, forKey: .menuBarOnly) ?? defaults.menuBarOnly
        launchAtLogin =
            try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        destinationBookmark =
            try c.decodeIfPresent(Data.self, forKey: .destinationBookmark)
        promptedForFolder =
            try c.decodeIfPresent(Bool.self, forKey: .promptedForFolder)
            ?? defaults.promptedForFolder
        // Absent means the settings predate iCloud saving: leave them be.
        prefersICloud = try c.decodeIfPresent(Bool.self, forKey: .prefersICloud) ?? false
    }

    private static let defaultsKey = "scanSettings"

    static func load() -> ScanSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
            let settings = try? JSONDecoder().decode(ScanSettings.self, from: data)
        else { return ScanSettings() }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

extension ScanSource: Codable {}
extension ScanMode: Codable {}
extension ScanContrast: Codable {}
extension PaperSize: Codable {}
extension PDFCompression: Codable {}

// Shortcuts parameter types. AppEnum implies Sendable, and a Sendable
// conformance has to live in the same file as the type it describes — so
// these sit here rather than beside the intents that use them.
//
// `nonisolated` on the extension is load-bearing: this target defaults to
// main-actor isolation, which would otherwise make these *conformances*
// main-actor-isolated, and App Intents reads parameter values off the main
// actor. Without it the build fails on Xcode 26 with "main actor-isolated
// conformance ... cannot satisfy conformance requirement for a 'Sendable'
// type parameter".
nonisolated extension ScanSource: AppEnum {
    nonisolated static let typeDisplayRepresentation: TypeDisplayRepresentation = "Sides"

    nonisolated static var caseDisplayRepresentations: [ScanSource: DisplayRepresentation] {
        [
            .duplex: "Both sides",
            .front: "Front side",
            .back: "Back side",
        ]
    }
}

nonisolated extension ScanMode: AppEnum {
    nonisolated static let typeDisplayRepresentation: TypeDisplayRepresentation = "Colour mode"

    nonisolated static var caseDisplayRepresentations: [ScanMode: DisplayRepresentation] {
        [
            .color: "Colour",
            .gray: "Grayscale",
            .lineart: "Black & white",
        ]
    }
}

/// Resolves and caches security-scoped destination folders. Each distinct
/// bookmark starts access once for the app's lifetime (the matching stop is
/// intentionally omitted — the grant must outlive every save).
nonisolated final class DestinationAccess: Sendable {
    static let shared = DestinationAccess()
    private let cache = Mutex<[Data: URL]>([:])

    func resolve(bookmark: Data) -> URL? {
        // Resolved under the lock, so one bookmark starts access only once.
        cache.withLock { cache in
            if let cached = cache[bookmark] { return cached }
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
            #endif
            guard
                let url = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: options,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale)
            else { return nil }
            _ = url.startAccessingSecurityScopedResource()
            cache[bookmark] = url
            return url
        }
    }
}

/// The app's own folder in iCloud Drive ("Cendatur"), where scans are saved
/// by default. It exists only while the Mac is signed in to iCloud with
/// iCloud Drive on, and the sandbox opens it only once it has been located
/// in this launch — so nothing is known until `locate()` has run.
nonisolated final class ICloudFolder: Sendable {
    static let shared = ICloudFolder()
    static let containerID = "iCloud.com.twarge.cendatur"
    static let displayName = "iCloud Drive ▸ Cendatur"

    private let located = Mutex<URL?>(nil)

    var url: URL? {
        located.withLock { $0 }
    }

    /// Finds (and creates) the folder. This can block on the iCloud daemon,
    /// so call it off the main thread.
    @discardableResult
    func locate() -> URL? {
        var documents: URL?
        if FileManager.default.ubiquityIdentityToken != nil,
            let container = FileManager.default.url(
                forUbiquityContainerIdentifier: Self.containerID)
        {
            let folder = container.appendingPathComponent("Documents", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            documents = folder
        }
        located.withLock { $0 = documents }
        return documents
    }
}

/// A document being produced: pages accumulate while scanning, straighten in
/// the background, and the PDF (re)saves as work completes. Lives as the
/// engine's `current` document while visible in the grid, then — if work is
/// still pending when a new scan starts — as a background "in process" row
/// until its last page is straightened and the final PDF is written.
@MainActor
@Observable
final class ActiveDocument: Identifiable {
    /// Also the document's identity in the scan library.
    let id = UUID()
    var pages: [ScannedPage] = []
    var url: URL?
    var pendingName: String?
    /// Accepts more batches (combine mode, not yet finalized).
    var isOpen = true
    /// No longer the current document; discard once work drains.
    var isRetired = false
    /// Pages still being straightened.
    var processingRemaining = 0
    /// A save should run when processing drains.
    var needsFinalSave = false
    /// A name has already been proposed for this document; later batches
    /// appended to it don't re-open the question.
    var didSuggestName = false
    /// Pages found blank and taken out, in scan order, so they can be put back.
    var skippedBlankPages: [ScannedPage] = []
    /// A PDF write is under way; another request waits for it, then writes
    /// once more with whatever the pages are by then.
    var isWriting = false
    var needsRewrite = false

    var displayName: String {
        url?.deletingPathExtension().lastPathComponent ?? pendingName ?? ""
    }

    init(pendingName: String? = nil) {
        self.pendingName = pendingName
    }
}

nonisolated extension Array where Element: Identifiable {
    /// The elements in `ids` taken out, in the order they stand, and put
    /// back as one run at `offset` — an index into the array as it is now,
    /// the way `move(fromOffsets:toOffset:)` counts.
    func moving(_ ids: Set<Element.ID>, toOffset offset: Int) -> [Element] {
        let moved = filter { ids.contains($0.id) }
        var rest = filter { !ids.contains($0.id) }
        let landing = self[..<Swift.min(Swift.max(0, offset), count)]
            .filter { !ids.contains($0.id) }.count
        rest.insert(contentsOf: moved, at: landing)
        return rest
    }

    /// The elements in the order `ids` gives. Ones `ids` doesn't name — added
    /// since that order was taken — keep their relative order after the rest.
    func ordered(like ids: [Element.ID]) -> [Element] {
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return enumerated()
            .sorted { lhs, rhs in
                (rank[lhs.element.id] ?? ids.count + lhs.offset)
                    < (rank[rhs.element.id] ?? ids.count + rhs.offset)
            }
            .map(\.element)
    }
}

nonisolated struct ScannedPage: Identifiable {
    let id = UUID()
    var image: CGImage
    let dpi: Int
    /// When the page came off the scanner — the order pages put back after
    /// being skipped as blank return to.
    let scannedAt = ContinuousClock.now
    /// True while the page is being auto-rotated/straightened in the background.
    var isProcessing = false
    /// Found blank; it's taken out once its batch has finished processing.
    var isBlank = false
    /// Set when auto size detection snapped this page to a standard size:
    /// the PDF page takes this size and the image is centered on it.
    var snappedSizeName: String?
    var snappedSizeMM: CGSize?
    /// The page's words and their positions, written into the PDF as an
    /// invisible layer so the scan can be searched and copied.
    var textLines: [TextLayer.Line] = []
    /// Where a flattened page has music, laid out as its text lines are.
    var staves: [CGRect] = []

    #if os(macOS)
    var thumbnail: NSImage {
        NSImage(cgImage: image, size: naturalSizeInPoints)
    }
    #endif

    /// The image's physical size in PDF points, from pixel size and scan DPI.
    var naturalSizeInPoints: CGSize {
        CGSize(
            width: CGFloat(image.width) * 72.0 / CGFloat(dpi),
            height: CGFloat(image.height) * 72.0 / CGFloat(dpi)
        )
    }

    /// The PDF page size: the snapped standard size when there is one,
    /// otherwise the image's natural size.
    /// The page a quarter turn round, with the paper size it snapped to
    /// turned with it. The text layer is left off: its lines ran the other
    /// way, so the page has to be read again.
    func rotated(clockwise: Bool) -> ScannedPage? {
        guard var turned = image.rotated(byDegreesClockwise: clockwise ? 90 : 270) else {
            return nil
        }
        if image.bitsPerPixel == 1 {
            // Turning works in 8-bit gray; black and white goes back to one bit.
            guard let packed = PageTone.repacked(turned) else { return nil }
            turned = packed
        }
        var page = self
        page.image = turned
        page.snappedSizeMM = snappedSizeMM.map { CGSize(width: $0.height, height: $0.width) }
        page.textLines = []
        page.staves = staves.map {
            clockwise
                ? CGRect(x: $0.minY, y: 1 - $0.maxX, width: $0.height, height: $0.width)
                : CGRect(x: 1 - $0.maxY, y: $0.minX, width: $0.height, height: $0.width)
        }
        return page
    }

    var sizeInPoints: CGSize {
        if let snappedSizeMM {
            return CGSize(
                width: snappedSizeMM.width / 25.4 * 72.0,
                height: snappedSizeMM.height / 25.4 * 72.0)
        }
        return naturalSizeInPoints
    }
}
