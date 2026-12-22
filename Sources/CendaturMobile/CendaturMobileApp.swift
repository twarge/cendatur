import SwiftUI
import UIKit

/// Cendatur for iPhone and iPad: scans over Wi-Fi with the Mac app's own
/// engine, and keeps the PDFs in the same iCloud Drive folder.
@main
struct CendaturMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let engine = ScannerEngine.shared
    private let background = BackgroundWork()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(engine)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: background.end(engine)
            case .background: background.begin(engine)
            default: break
            }
        }
        // A stack takes longer than the screen stays on by itself.
        .onChange(of: engine.isBusy) { _, isBusy in
            UIApplication.shared.isIdleTimerDisabled = isBusy
        }
    }
}

/// What happens when the app leaves the screen: a scan under way is finished,
/// as far as iOS allows, and then the scanner is let go for other devices.
@MainActor
private final class BackgroundWork {
    private var isInBackground = false

    func begin(_ engine: ScannerEngine) {
        guard !isInBackground else { return }
        isInBackground = true
        let time = BackgroundTime {
            // Out of time. Stopping ends the job after the sheet under way,
            // which beats leaving the scanner in the middle of one.
            engine.cancelScan()
        }
        Task {
            // The scanner first: others may be waiting for it, and the pages
            // can be finished without it.
            while isInBackground, engine.isBusy {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if isInBackground { await engine.pauseWiFi() }
            while isInBackground, engine.isSaving || engine.isProcessingAnywhere {
                try? await Task.sleep(for: .milliseconds(200))
            }
            time.end()
        }
    }

    func end(_ engine: ScannerEngine) {
        isInBackground = false
        engine.resumeWiFi()
        ScanLibrary.shared.refresh()
    }
}

/// The minute or so iOS gives an app to finish what it was doing.
@MainActor
private final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(expiring: @escaping @MainActor () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated {
                expiring()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
