import AppKit
import SwiftUI

/// Applies the activation policy, closes the initial window in menu-bar-only
/// mode, and owns the hardware-scan toast panel.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let toast = ScanToastController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        ScreenshotMode.start()
        let engine = ScannerEngine.shared
        let menuBarOnly = engine.settings.menuBarOnly

        NSApp.setActivationPolicy(menuBarOnly ? .accessory : .regular)
        MenuBarController.shared.setVisible(menuBarOnly)
        if !menuBarOnly {
            NSApp.activate(ignoringOtherApps: true)
        }

        engine.onHardwareScanStarted = { [weak self] in
            guard ScannerEngine.shared.settings.menuBarOnly else { return }
            self?.toast.show(engine: ScannerEngine.shared)
        }
        engine.onHardwareScanFinished = { [weak self] in
            self?.toast.scanFinished(engine: ScannerEngine.shared)
            // The file isn't final when the paper stops: straightening, the
            // text layer and the save all still have to drain before there's
            // anything worth pointing someone at.
            Task { @MainActor in
                let engine = ScannerEngine.shared
                let pages = engine.pages.count
                try? await engine.settle()
                guard let url = engine.documentURL, pages > 0 else { return }
                await ScanNotifier.shared.scanFinished(url: url, pages: pages)
            }
        }
        ScanNotifier.shared.start()
        StartScanIntent.start = { Task { await ScannerEngine.shared.scan() } }

        if menuBarOnly {
            // The WindowGroup opens its window on launch; a menu-bar app
            // should start with only its status item.
            DispatchQueue.main.async {
                NSApp.windows.filter(\.canBecomeMain).forEach { $0.close() }
            }
        }

        // Test hook: lets automated checks show the About panel without menu access.
        if ProcessInfo.processInfo.environment["CENDATUR_SHOW_ABOUT"] != nil {
            AboutPanel.show()
        }
        // Test hook: shows the hardware-scan toast for layout verification.
        if ProcessInfo.processInfo.environment["CENDATUR_TEST_TOAST"] != nil {
            toast.show(engine: engine)
        }
        // Test hook: starts a scan shortly after launch (needs paper loaded).
        if ProcessInfo.processInfo.environment["CENDATUR_TEST_SCAN"] != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                await ScannerEngine.shared.scan()
            }
        }
    }

    /// Links from the desktop widget: `cendatur://scan` and
    /// `cendatur://open/<scan id>`.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == WidgetShared.urlScheme {
            switch url.host {
            case "scan":
                Task { await ScannerEngine.shared.scan() }
            case "open":
                ScanLibrary.shared.refresh()
                let id = UUID(uuidString: url.lastPathComponent)
                if let scan = ScanLibrary.shared.documents.first(where: { $0.id == id }) {
                    NSWorkspace.shared.open(scan.url)
                }
            default:
                break
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !ScannerEngine.shared.settings.menuBarOnly
    }
}

@main
struct CendaturApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let engine = ScannerEngine.shared

    var body: some Scene {
        // A single-instance Window (not WindowGroup): one scanner, one
        // session — this also removes File > New Window.
        Window("Cendatur", id: "main") {
            ContentView()
                .environment(engine)
        }
        .defaultSize(width: 960, height: 640)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Cendatur") { AboutPanel.show() }
            }
            CendaturCommands()
        }

        Settings {
            SettingsView()
                .environment(engine)
        }
        .defaultSize(width: 520, height: 620)
        .windowResizability(.contentMinSize)

        // File ▸ Photograph Book.
        Window("Photograph Book", id: BookCameraView.windowID) {
            BookCameraView()
                .environment(engine)
                .frame(minWidth: 620, minHeight: 480)
        }
        .defaultSize(width: 900, height: 720)
        // It turns a camera on; it shouldn't come back unasked at launch.
        .restorationBehavior(.disabled)

        // Help ▸ Scanner Diagnostics, and Settings ▸ Diagnostics.
        Window("Scanner Diagnostics", id: DiagnosticsView.windowID) {
            DiagnosticsView()
                .environment(engine)
        }
        .defaultSize(width: 760, height: 560)
        .windowResizability(.contentMinSize)
        // A run holds the scanner; it shouldn't come back unasked at launch.
        .restorationBehavior(.disabled)
    }
}
