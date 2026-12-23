#if os(macOS)
import AppKit
#endif
import ImageIO
import SwiftUI

/// Launch arguments that put Cendatur in a known state for screenshots, as
/// `scripts/screenshots.sh` takes them. Without `-ScreenshotMode YES` none of
/// them does anything.
///
///     -ScreenshotMode YES            no USB, no network, no scanner button, no
///                                    iCloud; the settings at their defaults with
///                                    Paper on Auto; on the Mac, scans go to a
///                                    folder of the run's own
///     -ScreenshotPages <folder>      a fake scanner: documents made from the
///                                    pages in the folder (below)
///     -ScreenshotView main           main | review | settings on the Mac,
///                                    home | scan | setup on iPhone and iPad
///     -ScreenshotScanner "<name>"    the name the scanner gives itself
///     -ScreenshotWindow 1180x760     the window's size, in points (Mac)
///     -ScreenshotAppearance dark     light | dark, whatever the system's (Mac)
///
/// The pages folder holds a folder per document, named
/// "<yyyy-MM-dd HH.mm> <document name>", with the document's pages as images
/// in name order. Each document is written as a PDF, dated from its folder's
/// name, oldest first. In `main` the newest is left open as the scan in
/// progress, its name selected in the name field as a fresh scan's is; in
/// `review` it is saved and selected in the sidebar. `settings` shows the
/// Settings window alone.
///
/// On iPhone and iPad the scanner is an iX500 on Wi-Fi. `home` lists every
/// document as saved, with the scanner ready; `scan` leaves the newest open as
/// the scan in progress; `setup` shows the sheet that finds a scanner, having
/// found this one, with no scanner set up yet.
///
/// A sandboxed copy can read the folder only once it has been handed it, so
/// the script also opens the folder with the app (`open -a`).
///
/// Each is a launch argument, so it lasts for that run only and is never
/// saved: the argument domain sits above the app's own settings.
enum ScreenshotMode {
    enum Shot: String {
        case main, review, settings
        case home, scan, setup
    }

    private static var defaults: UserDefaults { .standard }

    static var isOn: Bool { defaults.bool(forKey: "ScreenshotMode") }

    static var shot: Shot {
        defaults.string(forKey: "ScreenshotView").flatMap(Shot.init) ?? .main
    }

    static var scannerName: String? {
        isOn ? defaults.string(forKey: "ScreenshotScanner") : nil
    }

    static var pagesFolder: URL? {
        guard isOn, let path = defaults.string(forKey: "ScreenshotPages") else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// The settings every screenshot shows: a new install's, with Paper on
    /// Auto. Nothing is read from, or left in, the app's own settings.
    static var settings: ScanSettings {
        var settings = ScanSettings()
        settings.paperSize = .auto
        settings.promptedForFolder = true
        #if os(iOS)
        if shot != .setup { settings.wifiScanner = wifiScanner.map(SavedWiFiScanner.init) }
        #endif
        return settings
    }

    #if os(iOS)
    /// The scanner on Wi-Fi, as its answer to a search would describe it, at
    /// an address that is nobody's in particular.
    static var wifiScanner: WiFiScannerInfo? {
        guard isOn, let name = scannerName, let address = IPv4Address("192.168.1.20"),
            let host = IPv4Address("192.168.1.10")
        else { return nil }
        return WiFiScannerInfo(
            demo: name, modelName: "ScanSnap iX500", address: address, localAddress: host)
    }
    #endif

    /// Where the run's scans are written: a temporary folder in the
    /// container, emptied at each launch, or on iOS the app's documents
    /// folder, which the library lists. nil outside screenshot mode.
    static var scansFolder: URL? {
        guard isOn else { return nil }
        #if os(iOS)
        return .documentsDirectory
        #else
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("Screenshot Scans", isDirectory: true)
        #endif
    }

    #if os(macOS)
    /// Called once, as the app finishes launching.
    static func start() {
        guard isOn else { return }
        switch defaults.string(forKey: "ScreenshotAppearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    /// The window size the screenshot wants, from `-ScreenshotWindow WxH`.
    static var windowSize: CGSize? {
        guard isOn, let text = defaults.string(forKey: "ScreenshotWindow") else { return nil }
        let parts = text.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }
    #endif

    // MARK: - The fake scanner

    /// One document of the pages folder.
    struct Demo {
        let name: String
        let date: Date
        let pages: [URL]
    }

    private static var staging: Task<UUID?, Never>?

    /// Scans the documents in the pages folder: the older ones straight to
    /// PDFs in the library, the newest as `main` or `review` wants it.
    /// Returns the newest document's identity in the library. Once a launch:
    /// the window's `task` can start more than once, and a second scan of
    /// the same pages would list every document twice.
    static func stage(engine: ScannerEngine, library: ScanLibrary) async -> UUID? {
        if let staging { return await staging.value }
        let task = Task { await scan(engine: engine, library: library) }
        staging = task
        return await task.value
    }

    private static func scan(engine: ScannerEngine, library: ScanLibrary) async -> UUID? {
        guard let folder = pagesFolder, let scans = scansFolder else { return nil }
        let demos = await documents(in: folder)
        #if os(iOS)
        // The app's own documents folder: only an earlier run's PDFs go.
        for demo in demos {
            try? FileManager.default.removeItem(
                at: scans.appendingPathComponent("\(demo.name).pdf"))
        }
        #else
        try? FileManager.default.removeItem(at: scans)
        try? FileManager.default.createDirectory(at: scans, withIntermediateDirectories: true)
        #endif
        guard let newest = demos.last else {
            engine.lastError = "No pages in \(folder.path)"
            return nil
        }
        for demo in demos.dropLast() {
            let pages = scannedPages(demo, settings: engine.settings)
            let url = scans.appendingPathComponent("\(demo.name).pdf")
            try? PDFBuilder.write(pages: pages, to: url, compression: engine.settings.compression)
            dated(url, demo.date)
            library.noteSaved(id: UUID(), url: url)
        }

        let document = ActiveDocument(pendingName: newest.name)
        document.pages = scannedPages(newest, settings: engine.settings)
        await engine.adoptScannedDocument(document)
        guard let url = document.url else { return nil }
        dated(url, newest.date)
        if shot == .review || shot == .home {
            engine.done()
        }
        library.refresh()
        return document.id
    }

    /// The documents in the folder, oldest first. The sandboxed copy is
    /// handed the folder by an open event that may arrive after the window
    /// does, so wait a little for it to become readable.
    private static func documents(in folder: URL) async -> [Demo] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let manager = FileManager.default
        for _ in 0..<50 {
            if let names = try? manager.contentsOfDirectory(atPath: folder.path) {
                return names.sorted().compactMap { name -> Demo? in
                    guard name.count > 17,
                        let date = formatter.date(from: String(name.prefix(16)))
                    else { return nil }
                    let directory = folder.appendingPathComponent(name, isDirectory: true)
                    let pages = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
                        .filter { !$0.hasPrefix(".") }
                        .sorted()
                        .map { directory.appendingPathComponent($0) }
                    guard !pages.isEmpty else { return nil }
                    return Demo(name: String(name.dropFirst(17)), date: date, pages: pages)
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return []
    }

    /// The pages as the scanner and the straightening would have left them:
    /// read at the resolution the image file gives, and, with Paper on Auto,
    /// snapped to the standard size they are near.
    private static func scannedPages(_ demo: Demo, settings: ScanSettings) -> [ScannedPage] {
        demo.pages.compactMap { url in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return nil }
            let properties =
                CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let dpi = (properties?[kCGImagePropertyDPIWidth] as? Double).map { Int($0.rounded()) }
            var page = ScannedPage(image: image, dpi: dpi ?? settings.resolution)
            if settings.paperSize == .auto,
                let snapped = PageGeometry.snappedSize(
                    widthMM: Double(image.width) / Double(page.dpi) * 25.4,
                    heightMM: Double(image.height) / Double(page.dpi) * 25.4) {
                page.snappedSizeName = snapped.name
                page.snappedSizeMM = CGSize(width: snapped.widthMM, height: snapped.heightMM)
            }
            return page
        }
    }

    private static func dated(_ url: URL, _ date: Date) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

#if os(iOS)
extension WiFiScannerInfo {
    /// A scanner nobody has heard from, for `ScreenshotMode`.
    fileprivate init(
        demo name: String, modelName: String, address: IPv4Address, localAddress: IPv4Address
    ) {
        self.address = address
        self.localAddress = localAddress
        discoveryPort = VENS.discoveryPort
        interfaceVersion = 1
        scanPort = 1
        controlPort = 1
        mac = Data([0x02, 0, 0, 0, 0, 1])
        self.name = name
        self.modelName = modelName
        hasPassword = true
        isInUseOverUSB = false
    }
}
#endif

#if os(macOS)
extension ContentView {
    /// Puts the window in the state the screenshot shows, once the fake
    /// scanner has made its documents.
    func stageScreenshot() async {
        guard ScreenshotMode.isOn, ScreenshotMode.shot != .settings else { return }
        let newest = await ScreenshotMode.stage(engine: engine, library: library)
        switch ScreenshotMode.shot {
        case .main:
            // As a fresh scan offers its name: focused, and all selected.
            draftName = engine.documentDisplayName
            lastEngineName = draftName
            nameFieldFocused = true
            try? await Task.sleep(for: .milliseconds(300))
            (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
        case .review:
            selection = library.documents.first { $0.id == newest }?.url
        default:
            break
        }
    }
}

extension View {
    /// Sizes and places the window a screenshot shows, and brings the app to
    /// the front so the window draws as the active one. For the Settings
    /// shot the main window opens the Settings window and steps aside.
    /// Nothing outside screenshot mode.
    @ViewBuilder
    func screenshotWindow(_ role: ScreenshotMode.Shot) -> some View {
        let shown: ScreenshotMode.Shot = ScreenshotMode.shot == .settings ? .settings : .main
        if let size = ScreenshotMode.windowSize, role == shown {
            background(ScreenshotWindowSizer(size: size, dropsFocus: role == .settings))
        } else if ScreenshotMode.windowSize != nil, role == .main {
            background(ScreenshotSettingsOpener())
        } else {
            self
        }
    }
}

/// Opens the Settings window and hides the main window it was opened from.
private struct ScreenshotSettingsOpener: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        WindowReader { window in
            openSettings()
            window.orderOut(nil)
            NSApp.activate()
        }
    }
}

/// Calls `found` with the window this view lands in, once.
private struct WindowReader: NSViewRepresentable {
    let found: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { ReaderView(found: found) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ReaderView: NSView {
        let found: @MainActor (NSWindow) -> Void
        private var done = false

        init(found: @escaping @MainActor (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !done else { return }
            done = true
            DispatchQueue.main.async { [found] in found(window) }
        }
    }
}

private struct ScreenshotWindowSizer: NSViewRepresentable {
    let size: CGSize
    /// Takes the focus from the first text field, which would otherwise
    /// wear a focus ring and its text selected.
    let dropsFocus: Bool

    func makeNSView(context: Context) -> NSView { SizingView(size: size, dropsFocus: dropsFocus) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class SizingView: NSView {
        let size: CGSize
        let dropsFocus: Bool

        init(size: CGSize, dropsFocus: Bool) {
            self.size = size
            self.dropsFocus = dropsFocus
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// AppKit cuts a window down to the screen's height, and all of
        /// Settings is taller than a laptop's. The capture has the part below
        /// the screen's edge too. The window is SwiftUI's own, so its class's
        /// method is replaced rather than overridden.
        private static func allowTallerThanScreen(_ window: NSWindow) {
            let selector = #selector(NSWindow.constrainFrameRect(_:to:))
            guard let method = class_getInstanceMethod(type(of: window), selector) else { return }
            let unchanged: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = {
                _, frame, _ in frame
            }
            class_replaceMethod(
                type(of: window), selector, imp_implementationWithBlock(unchanged),
                method_getTypeEncoding(method))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // After SwiftUI has given the window its own size.
            DispatchQueue.main.async { [size, dropsFocus] in
                Self.allowTallerThanScreen(window)
                let visible = window.screen?.visibleFrame ?? .zero
                window.isRestorable = false
                window.setFrame(
                    NSRect(
                        x: visible.minX + 40, y: visible.maxY - size.height - 40,
                        width: size.width, height: size.height),
                    display: true)
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
                if dropsFocus { window.makeFirstResponder(nil) }
            }
            guard dropsFocus else { return }
            // The first text field takes the focus again as the window
            // finishes opening.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                window.makeFirstResponder(nil)
            }
        }
    }
}
#endif
