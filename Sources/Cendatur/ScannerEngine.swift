import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
final class ScannerEngine {
    static let shared = ScannerEngine()

    enum Status: Equatable {
        case idle
        case detecting
        case scanning(page: Int)
        case noScanner
        /// The diagnostics window has the scanner.
        case diagnosing
        /// The scanner on USB is being put on a Wi-Fi network.
        case settingUpNetwork
    }

    var status: Status = .idle {
        didSet {
            if isSettingsSyncDue, !isBusy { syncSettings() }
        }
    }
    var scannerName: String?
    /// Whether there is a scanner to use: plugged in, or answering over Wi-Fi.
    var scannerPresent = false
    /// Live USB presence of the scanner (event-driven via IOKit; the scanner
    /// powers its USB interface off when the feeder flap is closed). While
    /// it's plugged in, the one on Wi-Fi is left alone. Never on iOS.
    var isPluggedIn = false
    /// The scanner on Wi-Fi as it last answered; nil while it doesn't.
    var wifiScanner: WiFiScannerInfo?
    /// Wi-Fi is given up while an iOS app is in the background.
    var isWiFiPaused = false
    @ObservationIgnored var wifiTask: Task<Void, Never>?
    @ObservationIgnored var wifiButtonStop: CancelFlag?
    /// Another device took the scanner while this one waited for its button.
    /// It isn't taken back until someone scans from here again.
    @ObservationIgnored var hasYieldedWiFiButton = false
    /// The attached scanner is a model this driver has never been tested
    /// against — it answered the protocol, so it is being driven on the
    /// assumption that the family shares it.
    var isProvisionalScanner = false
    var lastError: String?
    var feederWasEmpty = false
    /// True while a PDF is being written. The write runs off the main
    /// actor, so the UI stays live and can show it.
    var isSaving = false

    /// True while the on-device model is reading the scan to propose a name.
    var isNaming = false

    /// The page currently coming out of the scanner, updated as rows arrive.
    var livePageImage: CGImage?
    var livePageFraction: Double?

    /// The document shown in the grid and named in the header.
    var current: ActiveDocument?
    /// Finalized documents whose straightening/saving is still draining.
    var backgroundDocuments: [ActiveDocument] = []

    /// Fired around scans triggered by the scanner's physical button.
    var onHardwareScanStarted: (() -> Void)?
    var onHardwareScanFinished: (() -> Void)?

    // Bridges for views that talk about "the" document.
    var pages: [ScannedPage] { current?.pages ?? [] }
    var documentURL: URL? { current?.url }
    var documentOpen: Bool { current.map { $0.isOpen && !$0.pages.isEmpty } ?? false }
    var documentDisplayName: String { current?.displayName ?? "" }
    /// URLs that belong to in-flight documents (hidden from the saved list).
    var inFlightURLs: Set<URL> {
        var documents = backgroundDocuments
        if let current { documents.append(current) }
        return Set(documents.compactMap(\.url))
    }

    var settings = ScanSettings.load() {
        didSet {
            settings.save()
            if !isTakingSyncedSettings, !hasTemporarySettings {
                settingsSync?.push(from: oldValue, to: settings)
            }
            #if os(macOS)
            if oldValue.hardwareButton != settings.hardwareButton {
                configureButtonWatch()
            }
            #endif
            if oldValue.wifiScanner?.mac != settings.wifiScanner?.mac
                || oldValue.wifiButton != settings.wifiButton {
                configureWiFi()
            }
            if oldValue.appendScans, !settings.appendScans {
                current?.isOpen = false
            }
            // The open PDF is rewritten at the new level, so its size is what
            // the header shows. Mid-scan, the batch's own save does it.
            if oldValue.compression != settings.compression, !isBusy,
                let document = current, document.url != nil, !document.pages.isEmpty {
                Task { await save(document) }
            }
        }
    }

    /// Set while a shortcut scans with settings of its own, which are neither
    /// for the user's other devices nor to be changed by them.
    @ObservationIgnored var hasTemporarySettings = false {
        didSet {
            if !hasTemporarySettings { syncSettings() }
        }
    }
    @ObservationIgnored private var settingsSync: SettingsSync?
    /// Settings have arrived that had to wait for a scan to end.
    @ObservationIgnored private var isSettingsSyncDue = false
    @ObservationIgnored private var isTakingSyncedSettings = false

    private var deviceID: String?
    private let sessionDirectory: URL
    #if os(macOS)
    private var watchTask: Task<Void, Never>?
    private var usbWatcher: USBWatcher?

    private static let scannerVendorID = 0x04C5
    #endif

    init() {
        sessionDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Cendatur", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: sessionDirectory, withIntermediateDirectories: true)
        if ScreenshotMode.isOn {
            // A scanner that is there and idle, with nothing reaching for
            // USB, the network, the scanner's button or iCloud: the pages
            // come from ScreenshotMode's fake scanner.
            settings = ScreenshotMode.settings
            scannerPresent = true
            #if os(macOS)
            isPluggedIn = true
            #endif
            scannerName = ScreenshotMode.scannerName
            deviceID = scannerName ?? "Screenshot scanner"
            return
        }
        startSettingsSync()
        #if os(macOS)
        configureButtonWatch()
        #endif
        locateICloudFolder()
        NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.locateICloudFolder() }
        }

        #if os(macOS)
        usbWatcher = USBWatcher(
            vendorID: Self.scannerVendorID, productID: nil
        ) { [weak self] present in
            Task { @MainActor in self?.scannerPresenceChanged(present) }
        }
        // IOKit unavailable: assume present rather than blocking scans.
        isPluggedIn = usbWatcher?.present ?? true
        #endif
        scannerPresent = isPluggedIn
        if isPluggedIn {
            Task { await self.detectScanner() }
        } else {
            status = .noScanner
        }
        configureWiFi()
    }

    #if os(macOS)
    private func scannerPresenceChanged(_ present: Bool) {
        isPluggedIn = present
        scannerPresent = present
        if present {
            Task { await detectScanner() }
        } else {
            deviceID = nil
            scannerName = nil
            isProvisionalScanner = false
            Task { await NativeScanner.shared.close() }
            if !isBusy { status = .noScanner }
        }
        // Whichever way the scanner went, the one on Wi-Fi is now to be
        // looked for or let go.
        configureWiFi()
    }
    #endif

    /// Whether Scan has something to try. A scanner on Wi-Fi that isn't
    /// answering is looked for again when asked to scan.
    var canScan: Bool {
        !isBusy && (scannerPresent || usesWiFi)
    }

    /// True while the scanner hardware is in use (background straightening
    /// does not count — new scans may start over it).
    var isBusy: Bool {
        switch status {
        case .detecting, .scanning, .diagnosing, .settingUpNetwork: true
        default: false
        }
    }

    // MARK: - Diagnostics

    /// Hands the scanner to the diagnostics window. Until `endDiagnostics`,
    /// nothing else uses it — not a scan, not the button watch (a press asked
    /// for there must not start a real scan), not re-detection. False when a
    /// scan already holds it.
    func beginDiagnostics() -> Bool {
        guard !isBusy else { return false }
        status = .diagnosing
        return true
    }

    /// Takes the scanner back and looks at it afresh: diagnostics may have
    /// dropped and reclaimed the connection along the way.
    func endDiagnostics() async {
        guard status == .diagnosing else { return }
        status = scannerPresent ? .idle : .noScanner
        await detectScanner()
    }

    /// True while any document still has pages being straightened.
    var isProcessingAnywhere: Bool {
        (current?.processingRemaining ?? 0) > 0
            || backgroundDocuments.contains { $0.processingRemaining > 0 }
    }

    /// What is happening to the current document right now, for the status
    /// line under its name. nil when nothing is in flight.
    var activity: String? {
        var scanningPage: Int?
        if case .scanning(let page) = status { scanningPage = page }
        return Self.activityDescription(
            scanningPage: scanningPage,
            isSaving: isSaving,
            isNaming: isNaming,
            pagesProcessing: current?.processingRemaining ?? 0)
    }

    /// The phases overlap — pages straighten while the next sheet feeds, and
    /// naming runs alongside straightening — so they're reported in the order
    /// that matters to someone waiting: what holds the paper, then what holds
    /// the controls, then the background work.
    nonisolated static func activityDescription(
        scanningPage: Int?, isSaving: Bool, isNaming: Bool, pagesProcessing: Int
    ) -> String? {
        if let scanningPage { return "Scanning page \(scanningPage)…" }
        if isSaving { return "Saving the PDF…" }
        if isNaming { return "Reading the scan to suggest a name…" }
        if pagesProcessing > 0 {
            return "Straightening \(pagesProcessing) page"
                + (pagesProcessing == 1 ? "…" : "s…")
        }
        return nil
    }

    // MARK: - Settings on other devices

    /// Unit tests are hosted by the app and must not change the user's
    /// settings elsewhere.
    private func startSettingsSync() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        let store = NSUbiquitousKeyValueStore.default
        settingsSync = SettingsSync(store: store)
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncSettings() }
        }
        store.synchronize()
        syncSettings()
    }

    /// Takes on what other devices have changed, once no scan is using the
    /// settings.
    private func syncSettings() {
        guard let settingsSync else { return }
        guard !isBusy, !hasTemporarySettings else {
            isSettingsSyncDue = true
            return
        }
        isSettingsSyncDue = false
        isTakingSyncedSettings = true
        defer { isTakingSyncedSettings = false }
        settings = settingsSync.reconciled(settings)
    }

    // MARK: - Detection

    func detectScanner() async {
        guard !isBusy else { return }
        if usesWiFi {
            await detectWiFiScanner()
            return
        }
        #if os(macOS)
        guard NativeScanner.isPresent() else {
            deviceID = nil
            scannerName = nil
            status = .noScanner
            return
        }
        status = .detecting
        lastError = nil
        defer { status = deviceID == nil ? .noScanner : .idle }

        do {
            let device = try await NativeScanner.shared.open()
            // Whatever the attached device reports about itself over USB. It
            // is read at runtime from the user's own hardware, not embedded
            // here, and appears only once that hardware is plugged in.
            let identity = "\(device.vendor) \(device.model)"
            deviceID = identity
            // A model this driver has never met is driven anyway, on the
            // assumption that the family shares one protocol. Say so, rather
            // than letting a guess look like a supported configuration.
            isProvisionalScanner = !device.isVerified
            scannerName = device.isVerified ? identity : "\(identity) — untested"
        } catch {
            deviceID = nil
            scannerName = nil
            isProvisionalScanner = false
            lastError = error.localizedDescription
        }
        #else
        status = .noScanner
        #endif
    }

    /// Makes sure there's a scanner to scan with, looking for one if need be.
    private func hasScannerReady() async -> Bool {
        if usesWiFi {
            await detectWiFiScanner()
            return wifiScanner != nil
        }
        if deviceID == nil { await detectScanner() }
        return deviceID != nil
    }

    private func scanBatch(
        startingAtPage index: Int, onEvent: @escaping @Sendable (BatchEvent) -> Void
    ) async throws -> BatchResult {
        #if os(macOS)
        if !usesWiFi {
            return try await NativeScanner.shared.scanBatch(
                settings: settings, startingAtPage: index, onEvent: onEvent)
        }
        #endif
        return try await scanOverWiFi(startingAtPage: index, onEvent: onEvent)
    }

    // MARK: - Scanning

    func scan() async {
        guard !isBusy else { return }
        feederWasEmpty = false
        lastError = nil

        let document = openDocument()

        guard await hasScannerReady() else { return }

        status = .scanning(page: document.pages.count + 1)

        do {
            let result = try await scanBatch(startingAtPage: document.pages.count) {
                [weak self] event in
                Task { @MainActor in self?.handleBatchEvent(event, for: document) }
            }
            livePageImage = nil
            livePageFraction = nil
            if result.feederWasEmpty {
                feederWasEmpty = true
            }
        } catch {
            livePageImage = nil
            livePageFraction = nil
            lastError = error.localizedDescription
        }

        if !document.pages.isEmpty {
            // Save now with whatever images exist (crash-safe); straightened
            // pages trigger a rewrite as they drain. Flagged before saving, so
            // a page that finishes during this write still gets written.
            if document.processingRemaining > 0 {
                document.needsFinalSave = true
            } else {
                takeOutBlankPages(from: document)
            }
            await save(document)
            // Reading the page and asking the model for a name takes a couple
            // of seconds — unattached, so the next sheet can go in meanwhile.
            Task { await self.suggestName(for: document) }
            if !settings.appendScans {
                document.isOpen = false
            }
        }
        status = .idle
    }

    /// The document new pages go into. A finalized one makes way for a new
    /// one; if it still has work draining it becomes a background "in
    /// process" row.
    func openDocument() -> ActiveDocument {
        if let document = current, !document.isOpen {
            retireCurrentDocument()
        }
        if let current { return current }
        let document = ActiveDocument(pendingName: Self.defaultDocumentName())
        current = document
        return document
    }

    private func handleBatchEvent(
        _ event: BatchEvent, for document: ActiveDocument
    ) {
        switch event {
        case .pageStarted(let index):
            status = .scanning(page: index + 1)
            livePageImage = nil
            livePageFraction = nil
        case .pagePartial(_, let image, let fraction):
            livePageImage = image
            livePageFraction = fraction
        case .pageComplete(_, let image):
            var page = ScannedPage(image: image, dpi: settings.resolution)
            let wantsProcessing =
                settings.autoRotate || settings.deskew || settings.paperSize == .auto
                || settings.autocrop || settings.searchableText || settings.skipBlankPages
                || settings.mode != .color || settings.contrast != .none
            page.isProcessing = wantsProcessing
            document.pages.append(page)
            livePageImage = nil
            livePageFraction = nil
            if wantsProcessing {
                startProcessing(pageID: page.id, in: document)
            }
        }
    }

    /// Straightens one page — and crops it to the sheet, in auto size mode
    /// (which also size-snaps it) or with Crop to content — concurrently;
    /// the grid shows a spinner on the page's cell meanwhile.
    /// Scanning (even of the next document) continues.
    ///
    /// A page found blank goes no further — it's about to be left out, so
    /// there's nothing worth reading or straightening on it.
    private func startProcessing(
        pageID: UUID, in document: ActiveDocument, checkingForBlank: Bool = true
    ) {
        document.processingRemaining += 1
        let checkBlank = checkingForBlank && settings.skipBlankPages
        let autoRotate = settings.autoRotate
        let deskew = settings.deskew
        let autoSize = settings.paperSize == .auto
        // Auto always crops to the sheet; a fixed size does when asked, for
        // paper smaller than the size it was scanned at.
        let cropToSheet = autoSize || settings.autocrop
        let searchable = settings.searchableText
        let tone = settings.mode
        let contrast = settings.contrast
        let dpi = settings.resolution
        guard let original = document.pages.first(where: { $0.id == pageID })?.image
        else {
            document.processingRemaining -= 1
            return
        }
        Task { @MainActor in
            #if os(iOS)
            await PageQueue.shared.enter()
            #endif
            let result = await Task.detached(priority: .utility) {
                var image = original
                var snapped: (name: String, widthMM: Double, heightMM: Double)? = nil
                if cropToSheet, let bounds = PageGeometry.contentBounds(of: image),
                    let cropped = image.cropping(to: bounds) {
                    image = cropped
                }
                if checkBlank, BlankPageDetector.isBlank(image, dpi: dpi) {
                    return (
                        image: image, snapped: snapped, textLines: [TextLayer.Line](),
                        isBlank: true)
                }
                if autoRotate {
                    let rotation = await OrientationDetector.rotationToUpright(for: image)
                    if rotation != 0,
                        let rotated = image.rotated(byDegreesClockwise: rotation) {
                        image = rotated
                    }
                }
                if deskew,
                    let angle = await OrientationDetector.skewCorrectionDegrees(for: image),
                    let straightened = image.rotatedBySmallAngle(degreesClockwise: angle) {
                    image = straightened
                }
                // Snap after all rotations so the measured orientation is final.
                if autoSize {
                    snapped = PageGeometry.snappedSize(
                        widthMM: Double(image.width) / Double(dpi) * 25.4,
                        heightMM: Double(image.height) / Double(dpi) * 25.4)
                }
                // Read the page last: the text layer's coordinates have to
                // describe the image as it will finally be drawn, after every
                // crop and rotation.
                let textLines = searchable ? await TextLayer.recognize(in: image) : []
                // Contrast, grayscale or black & white last of all, once
                // nothing else needs the page as it was scanned.
                if let toned = PageTone.render(
                    image, as: tone, contrast: contrast, dpi: dpi) {
                    image = toned
                }
                if image !== original { image = image.forKeeping }
                return (image: image, snapped: snapped, textLines: textLines, isBlank: false)
            }.value
            #if os(iOS)
            await PageQueue.shared.leave()
            #endif

            if let index = document.pages.firstIndex(where: { $0.id == pageID }) {
                document.pages[index].image = result.image
                document.pages[index].isProcessing = false
                document.pages[index].snappedSizeName = result.snapped?.name
                document.pages[index].snappedSizeMM = result.snapped.map {
                    CGSize(width: $0.widthMM, height: $0.heightMM)
                }
                document.pages[index].textLines = result.textLines
                document.pages[index].isBlank = result.isBlank
            }
            document.processingRemaining -= 1
            await self.processingDrained(for: document)
        }
    }

    func processingDrained(for document: ActiveDocument) async {
        guard document.processingRemaining == 0 else { return }
        if document.needsFinalSave {
            document.needsFinalSave = false
            takeOutBlankPages(from: document)
            await save(document)
        }
        if document.isRetired {
            backgroundDocuments.removeAll { $0.id == document.id }
            ScanLibrary.shared.refresh()
        }
    }

    /// Takes out the pages processing found blank, once the whole batch has
    /// been through it — so pages don't vanish and renumber mid-scan.
    ///
    /// A document blank from end to end keeps its pages: that's paper fed
    /// face down, or a blank sheet scanned on purpose, and an empty result
    /// would explain neither.
    private func takeOutBlankPages(from document: ActiveDocument) {
        let blank = document.pages.filter(\.isBlank)
        guard !blank.isEmpty, blank.count < document.pages.count else { return }
        document.pages.removeAll(where: \.isBlank)
        document.skippedBlankPages =
            (document.skippedBlankPages + blank).sorted { $0.scannedAt < $1.scannedAt }
    }

    /// Returns the pages skipped as blank to where they were scanned, and
    /// keeps them from being skipped again.
    ///
    /// Being judged blank spared them straightening and the text layer, so
    /// they get that now — whatever is on them was enough to be wanted.
    func restoreSkippedBlankPages() {
        guard !isBusy, let document = current, !document.skippedBlankPages.isEmpty
        else { return }
        let wantsProcessing =
            settings.autoRotate || settings.deskew || settings.paperSize == .auto
            || settings.searchableText || settings.mode != .color
        for var page in document.skippedBlankPages {
            page.isBlank = false
            page.isProcessing = wantsProcessing
            let index =
                document.pages.firstIndex { $0.scannedAt > page.scannedAt }
                ?? document.pages.endIndex
            document.pages.insert(page, at: index)
        }
        let restored = document.skippedBlankPages.map(\.id)
        document.skippedBlankPages = []
        if wantsProcessing {
            document.needsFinalSave = true
            for id in restored {
                startProcessing(pageID: id, in: document, checkingForBlank: false)
            }
        } else {
            Task { await save(document) }
        }
    }

    /// Moves the current document out of the way; it lingers as a background
    /// row while straightening or saving is still pending.
    private func retireCurrentDocument() {
        guard let document = current else { return }
        document.isOpen = false
        document.isRetired = true
        if document.processingRemaining > 0 || document.needsFinalSave {
            backgroundDocuments.append(document)
        }
        current = nil
        ScanLibrary.shared.refresh()
    }

    func cancelScan() {
        #if os(macOS)
        NativeScanner.shared.cancelFlag.cancel()
        #endif
        WiFiScanner.shared.cancelFlag.cancel()
    }

    /// Waits until everything queued for the current document has finished:
    /// straightening, the text layer, the suggested name and the final save.
    ///
    /// The paper stops moving well before the PDF is final, so anything that
    /// hands the file to someone else — an intent returning it to Shortcuts —
    /// has to wait here first. Gives up rather than hanging if work stalls.
    func settle(timeout: Duration = .seconds(180)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let pending =
                (current?.processingRemaining ?? 0) > 0
                || current?.needsFinalSave == true
                || isSaving || isNaming
            if !pending { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A discarded scan, kept whole so undo can bring it back.
    struct DiscardedScan {
        let document: ActiveDocument
        let from: URL?
        let inTrash: URL?
    }

    /// Abandons the scan in progress: its pages are dropped and the PDF
    /// written so far goes to the Trash, where it can still be recovered.
    @discardableResult
    func discardCurrent() -> DiscardedScan? {
        guard let document = current else { return nil }
        var trashed: NSURL?
        if let url = document.url {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            } catch {
                #if os(iOS)
                // Only iCloud Drive has a trash there. Undo writes the PDF
                // again from its pages.
                try? FileManager.default.removeItem(at: url)
                #endif
            }
        }
        current = nil
        feederWasEmpty = false
        lastError = nil
        ScanLibrary.shared.refresh()
        return DiscardedScan(
            document: document, from: document.url, inTrash: trashed as URL?)
    }

    /// Reinstates a discarded scan, taking its PDF back out of the Trash.
    func restore(_ discarded: DiscardedScan) {
        current = discarded.document
        if let inTrash = discarded.inTrash, let from = discarded.from,
            (try? FileManager.default.moveItem(at: inTrash, to: from)) != nil {
            ScanLibrary.shared.noteSaved(id: discarded.document.id, url: from)
        } else {
            // Emptied Trash, or a file moved since: the pages are still in
            // memory, so write it out again.
            Task { await save(discarded.document) }
        }
        ScanLibrary.shared.refresh()
    }

    /// Finalizes the current document: the next scan starts a new PDF.
    func done() {
        retireCurrentDocument()
        feederWasEmpty = false
        lastError = nil
    }

    /// Adopts a user-chosen scans folder: the security-scoped bookmark from
    /// the open panel's selection is what carries sandbox access to it.
    /// The app's iCloud Drive folder, once found; nil while signed out.
    private(set) var iCloudFolder: URL?
    /// The lookup in flight, for callers that must know the answer first.
    private(set) var iCloudLookup: Task<Void, Never>?

    /// Looks for the iCloud folder in the background. Unit tests are hosted
    /// by the app and must not reach into the user's iCloud Drive.
    private func locateICloudFolder() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        iCloudLookup = Task { [weak self] in
            let url = await Task.detached { ICloudFolder.shared.locate() }.value
            self?.iCloudFolder = url
        }
    }

    /// Where scans are saved. Reading it through the engine lets views
    /// follow the iCloud folder appearing or going away.
    var destinationURL: URL {
        if let folder = ScreenshotMode.scansFolder { return folder }
        _ = iCloudFolder
        return settings.destinationURL
    }

    var destinationDisplay: String {
        // A new install's default, where the screenshot run has no iCloud.
        if ScreenshotMode.isOn { return ICloudFolder.displayName }
        _ = iCloudFolder
        return settings.destinationDisplay
    }

    var savesToICloud: Bool {
        _ = iCloudFolder
        return settings.savesToICloud
    }

    /// Goes back to the iCloud Drive folder after another was chosen.
    func useICloudFolder() {
        var updated = settings
        updated.destinationBookmark = nil
        updated.destinationPath = ScanSettings().destinationPath
        updated.prefersICloud = true
        settings = updated
    }

    #if os(macOS)
    func setDestination(_ url: URL) {
        settings.destinationBookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil)
        settings.destinationPath = (url.path as NSString).abbreviatingWithTildeInPath
    }
    #endif

    /// Renames the current document (on disk once it exists).
    func renameDocument(to rawName: String) {
        guard let document = current else { return }
        let cleaned = Self.sanitizeFileName(rawName)
        guard !cleaned.isEmpty else { return }
        guard let currentURL = document.url else {
            document.pendingName = cleaned
            return
        }
        guard cleaned != currentURL.deletingPathExtension().lastPathComponent else { return }
        let destination = uniqueDocumentURL(
            in: currentURL.deletingLastPathComponent(), base: cleaned)
        do {
            try FileManager.default.moveItem(at: currentURL, to: destination)
            document.url = destination
            ScanLibrary.shared.noteSaved(id: document.id, url: destination)
        } catch {
            lastError = "Couldn't rename: \(error.localizedDescription)"
        }
    }

    nonisolated static func sanitizeFileName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".pdf") { name = String(name.dropLast(4)) }
        name = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Document persistence

    /// Writes/rewrites a document's PDF in the destination folder.
    ///
    /// One write at a time per document: asked again while one is running,
    /// it lets that one finish and then writes once more with the pages as
    /// they are by then. Two writes never share the staging file, and the
    /// last pages always reach the disk.
    private func save(_ document: ActiveDocument) async {
        guard !document.isWriting else {
            document.needsRewrite = true
            return
        }
        document.isWriting = true
        defer { document.isWriting = false }
        repeat {
            document.needsRewrite = false
            await write(document)
        } while document.needsRewrite
    }

    private func write(_ document: ActiveDocument) async {
        guard !document.pages.isEmpty else { return }
        do {
            let directory = destinationURL
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            if document.url == nil {
                let base = document.pendingName ?? Self.defaultDocumentName()
                document.url = uniqueDocumentURL(in: directory, base: base)
                document.pendingName = nil
            }
            guard let url = document.url else { return }
            let staging = sessionDirectory.appendingPathComponent("staging-\(document.id).pdf")
            // Rendering pages into a PDF is the slow part — tens of
            // megabytes per page — so it runs off the main actor.
            isSaving = true
            defer { isSaving = false }
            let pages = document.pages
            let compression = settings.compression
            try await Task.detached(priority: .userInitiated) {
                try PDFBuilder.write(pages: pages, to: staging, compression: compression)
            }.value
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: url)
            }
            ScanLibrary.shared.noteSaved(id: document.id, url: url)
        } catch {
            lastError = "Couldn't save PDF: \(error.localizedDescription)"
        }
    }

    nonisolated private static func defaultDocumentName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Scan \(formatter.string(from: Date()))"
    }

    /// Whether a name is one this app made up rather than one someone chose —
    /// including the " (2)" a collision adds. Only such a name gets replaced
    /// by a suggestion.
    nonisolated static func isDefaultDocumentName(_ name: String) -> Bool {
        name.wholeMatch(
            of: /Scan \d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}( \(\d+\))?/) != nil
    }

    // MARK: - Suggested names

    /// Names a new document after what's written on it, when the on-device
    /// model can read enough to say. Silent on failure: an unnamed scan keeps
    /// its timestamp, which is no worse than before.
    func suggestName(for document: ActiveDocument) async {
        guard settings.suggestNames, !document.didSuggestName else { return }
        // Anything but the timestamp name was chosen deliberately.
        guard Self.isDefaultDocumentName(document.displayName) else { return }
        document.didSuggestName = true

        let pages = document.pages.filter { !$0.isBlank }.prefix(NameSuggester.pagesRead)
        isNaming = true
        let suggestion = await NameSuggester.suggest(
            for: pages.map(\.image), besides: pages.map(\.staves))
        isNaming = false

        guard let suggestion else { return }
        // The document may have been finished, discarded, or named by hand
        // while the model was reading it.
        guard current === document,
            Self.isDefaultDocumentName(document.displayName)
        else { return }
        renameDocument(to: suggestion)
    }

    private func uniqueDocumentURL(in directory: URL, base: String) -> URL {
        var url = directory.appendingPathComponent("\(base).pdf")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) (\(counter)).pdf")
            counter += 1
        }
        return url
    }

    /// Makes `document` the scan in progress and writes its PDF, as a batch
    /// from the scanner would. Only screenshot mode's fake scanner calls it.
    func adoptScannedDocument(_ document: ActiveDocument) async {
        current = document
        await save(document)
    }

    /// Called when the user drags the current document's file out of the folder.
    func documentWasMoved(_ url: URL) {
        guard let document = current, document.url == url else { return }
        current = nil
    }

    // MARK: - Page management

    func deletePage(_ page: ScannedPage) {
        deletePages(withIDs: [page.id])
    }

    /// What a deletion took away, so it can be put back.
    struct PageDeletion {
        let document: ActiveDocument
        let entries: [(index: Int, page: ScannedPage)]
    }

    @discardableResult
    func deletePages(withIDs ids: Set<UUID>) -> PageDeletion? {
        guard !isBusy, let document = current else { return nil }
        let removed = document.pages.enumerated()
            .filter { ids.contains($0.element.id) }
            .map { (index: $0.offset, page: $0.element) }
        guard !removed.isEmpty else { return nil }
        document.pages.removeAll { ids.contains($0.id) }
        if document.pages.isEmpty {
            // All content removed: the document no longer has meaning.
            if let url = document.url {
                try? FileManager.default.removeItem(at: url)
            }
            current = nil
            ScanLibrary.shared.refresh()
        } else {
            Task { await save(document) }
        }
        return PageDeletion(document: document, entries: removed)
    }

    /// The order a document's pages stood in before a move, so it can be put
    /// back.
    struct PageOrder {
        let document: ActiveDocument
        let ids: [UUID]
    }

    /// Moves pages of the current document, keeping their order, to `offset`
    /// (an index into the pages as they stand), and rewrites the PDF. nil
    /// when nothing moved.
    @discardableResult
    func movePages(withIDs ids: Set<UUID>, toOffset offset: Int) -> PageOrder? {
        guard !isBusy, let document = current else { return nil }
        let before = document.pages.map(\.id)
        let moved = document.pages.moving(ids, toOffset: offset)
        guard moved.map(\.id) != before else { return nil }
        document.pages = moved
        Task { await save(document) }
        return PageOrder(document: document, ids: before)
    }

    /// Puts pages back in the order they had before a move.
    func restore(_ order: PageOrder) {
        let document = order.document
        document.pages = document.pages.ordered(like: order.ids)
        Task { await save(document) }
    }

    /// What a rotation turned, so it can be turned back.
    struct PageRotation {
        let document: ActiveDocument
        let ids: [UUID]
        let clockwise: Bool
        /// The text each page carried before: turning back restores it,
        /// rather than reading the page again.
        let textLines: [UUID: [TextLayer.Line]]
    }

    /// Turns pages of the current document a quarter turn and rewrites the
    /// PDF. A page still being straightened is left alone — straightening
    /// would put its own image back over the turned one. nil when nothing
    /// turned.
    @discardableResult
    func rotatePages(withIDs ids: Set<UUID>, clockwise: Bool) -> PageRotation? {
        guard !isBusy, let document = current else { return nil }
        var turned: [UUID] = []
        var previousText: [UUID: [TextLayer.Line]] = [:]
        for index in document.pages.indices {
            let page = document.pages[index]
            guard ids.contains(page.id), !page.isProcessing,
                var rotated = page.rotated(clockwise: clockwise)
            else { continue }
            rotated.image = rotated.image.forKeeping
            previousText[page.id] = page.textLines
            document.pages[index] = rotated
            turned.append(page.id)
        }
        guard !turned.isEmpty else { return nil }
        // The image is saved at once; the text layer follows when read.
        Task { await save(document) }
        readTextAgain(
            on: turned.filter { settings.searchableText || previousText[$0]?.isEmpty == false },
            in: document)
        return PageRotation(
            document: document, ids: turned, clockwise: clockwise, textLines: previousText)
    }

    /// Turns pages back and gives them their old text layer.
    func restore(_ rotation: PageRotation) {
        let document = rotation.document
        for index in document.pages.indices where rotation.ids.contains(document.pages[index].id) {
            guard var back = document.pages[index].rotated(clockwise: !rotation.clockwise)
            else { continue }
            back.textLines = rotation.textLines[back.id] ?? []
            document.pages[index] = back
        }
        Task { await save(document) }
    }

    /// Reads turned pages again for their text layer. A reading that comes
    /// back after the page has been turned again (or the turn undone)
    /// describes an image the page no longer has, and is dropped.
    ///
    /// Counted as processing, so the document's final save waits for it,
    /// as it does for straightening.
    private func readTextAgain(on ids: [UUID], in document: ActiveDocument) {
        guard !ids.isEmpty else { return }
        document.needsFinalSave = true
        for id in ids {
            guard let page = document.pages.first(where: { $0.id == id }) else { continue }
            let image = page.image, staves = page.staves
            document.processingRemaining += 1
            Task { @MainActor in
                let lines = await Task.detached(priority: .utility) {
                    await TextLayer.recognize(in: image, besides: staves)
                }.value
                if let index = document.pages.firstIndex(where: { $0.id == id }),
                    document.pages[index].image === image {
                    document.pages[index].textLines = lines
                }
                document.processingRemaining -= 1
                await self.processingDrained(for: document)
            }
        }
    }

    /// Puts deleted pages back where they were and rewrites the PDF.
    func restore(_ deletion: PageDeletion) {
        let document = deletion.document
        // Ascending, so each insertion index still means what it did when the
        // pages were taken out.
        for entry in deletion.entries.sorted(by: { $0.index < $1.index }) {
            document.pages.insert(entry.page, at: min(entry.index, document.pages.count))
        }
        // Deleting the last page retires the document; bringing a page back
        // brings the document with it.
        if current == nil { current = document }
        Task { await save(document) }
    }

    #if os(macOS)
    // MARK: - Hardware button watch

    private func configureButtonWatch() {
        watchTask?.cancel()
        watchTask = nil
        guard settings.hardwareButton else { return }
        watchTask = Task { [weak self] in
            // Require seeing "released" once before triggering, so a latched or
            // held button can't fire a scan the moment the watcher starts.
            var previouslyPressed = true
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                guard self.status == .idle, self.isPluggedIn, self.deviceID != nil
                else { continue }

                guard let pressed = await NativeScanner.shared.scanButtonPressed() else {
                    continue
                }
                if pressed, !previouslyPressed {
                    self.onHardwareScanStarted?()
                    await self.scan()
                    self.onHardwareScanFinished?()
                }
                previouslyPressed = pressed
            }
        }
    }
    #endif
}

/// Lets a few pages at a time through straightening and reading. Each is tens
/// of megabytes while it's worked on, and a scanner feeds them faster than a
/// phone gets through them.
actor PageQueue {
    static let shared = PageQueue(places: 2)
    /// Photos are larger still, and flattening one keeps every core busy.
    static let photos = PageQueue(places: 1)

    private var places: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(places: Int) { self.places = places }

    func enter() async {
        if places > 0 {
            places -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    func leave() {
        if waiting.isEmpty { places += 1 } else { waiting.removeFirst().resume() }
    }
}
