import Foundation

/// The scanner on Wi-Fi: the only kind there is on iOS, and on a Mac the one
/// used while none is plugged in.
extension ScannerEngine {
    var usesWiFi: Bool {
        !isPluggedIn && settings.wifiScanner != nil
    }

    // MARK: - Choosing one

    /// Checks that the scanner lets this device in, and makes it the one to
    /// scan with from now on.
    ///
    /// - Parameter registering: give an iX1300 that has no host ID one.
    func useWiFiScanner(
        _ scanner: WiFiScannerInfo, password: String?, registering: Bool = false
    ) async throws {
        guard !isBusy else { return }
        stopWaitingForWiFiButton()
        status = .detecting
        defer { status = scannerPresent ? .idle : .noScanner }

        let tried = password ?? WiFiPassword.read(for: scanner.mac)
        if registering {
            try await WiFiScanner.shared.register(with: scanner, password: tried)
        } else {
            try await WiFiScanner.shared.checkIn(with: scanner, password: tried)
        }
        if let password { WiFiPassword.store(password, for: scanner.mac) }
        lastError = nil
        settings.wifiScanner = SavedWiFiScanner(scanner)
        noteWiFiScanner(scanner)
    }

    #if os(macOS)
    enum NetworkSetupUnavailable: Error, LocalizedError {
        case busy, unplugged

        var errorDescription: String? {
            switch self {
            case .busy: "Cendatur is using the scanner. Try again when it's finished."
            case .unplugged: "Plug the scanner in to this Mac and open its lid."
            }
        }
    }

    /// Runs `body` with the scanner on USB to itself: no scan, no button
    /// watch and no detection comes between its commands.
    func withScannerForNetworkSetup<Result: Sendable>(
        _ body: () async throws -> Result
    ) async throws -> Result {
        guard isPluggedIn else { throw NetworkSetupUnavailable.unplugged }
        guard !isBusy else { throw NetworkSetupUnavailable.busy }
        status = .settingUpNetwork
        defer { status = scannerPresent ? .idle : .noScanner }
        return try await body()
    }

    /// Makes the scanner that has just joined the network the one to scan
    /// with over Wi-Fi. False when it wants something first, or can't be
    /// reached from here.
    func useScannerJustJoined(at address: IPv4Address?) async -> Bool {
        guard let address else { return false }
        let isThisOne: @Sendable (WiFiScannerInfo) -> Bool = { $0.address == address }
        guard
            let scanner = await WiFiDiscovery.scanners(
                known: [address], timeout: .seconds(12), until: isThisOne
            ).first(where: isThisOne)
        else { return false }
        try? await useWiFiScanner(scanner, password: nil)
        return settings.wifiScanner?.mac == scanner.mac
    }
    #endif

    func forgetWiFiScanner() {
        guard let saved = settings.wifiScanner else { return }
        WiFiPassword.store(nil, for: saved.mac)
        settings.wifiScanner = nil
        wifiScanner = nil
        guard !isPluggedIn else { return }
        scannerPresent = false
        scannerName = nil
        if !isBusy { status = .noScanner }
    }

    private func noteWiFiScanner(_ scanner: WiFiScannerInfo?) {
        wifiScanner = scanner
        guard usesWiFi else { return }
        scannerPresent = scanner != nil
        scannerName = scanner.map { "\($0.modelName) on Wi-Fi" }
        isProvisionalScanner = false
        if let scanner, settings.wifiScanner != SavedWiFiScanner(scanner) {
            settings.wifiScanner = SavedWiFiScanner(scanner)
        }
    }

    // MARK: - Finding it

    /// Looks for the scanner because someone asked, everywhere if need be.
    func detectWiFiScanner() async {
        guard let saved = settings.wifiScanner else { return }
        stopWaitingForWiFiButton()
        lastError = nil
        // Held for its button, it is there, though it may not say so to a probe.
        if wifiScanner != nil, await WiFiScanner.shared.isHolding(saved.mac) { return }
        guard !isBusy else { return }
        status = .detecting
        noteWiFiScanner(await saved.locate(searching: true))
        status = wifiScanner == nil ? .noScanner : .idle
        if wifiScanner == nil { lastError = WiFiError.noAnswer.localizedDescription }
    }

    #if os(macOS)
    private static let presenceInterval = Duration.seconds(30)
    #else
    private static let presenceInterval = Duration.seconds(10)
    #endif

    /// Starts, or stops, keeping an eye on the scanner on Wi-Fi and waiting
    /// for its button.
    func configureWiFi() {
        wifiTask?.cancel()
        wifiTask = nil
        stopWaitingForWiFiButton()
        hasYieldedWiFiButton = false
        // Unit tests are hosted by the app, and must leave the scanner alone.
        guard NSClassFromString("XCTestCase") == nil, !ScreenshotMode.isOn else { return }
        guard usesWiFi, !isWiFiPaused else {
            Task { await WiFiScanner.shared.endSession() }
            return
        }
        if !settings.wifiButton {
            Task { await WiFiScanner.shared.endSession() }
        }
        wifiTask = Task { [weak self] in
            // The whole network is searched once, in case the scanner's
            // address has changed. After that only a request to scan does it.
            var searching = true
            while !Task.isCancelled {
                guard let self else { return }
                var pause = Self.presenceInterval
                if self.isBusy {
                    pause = .seconds(1)
                } else {
                    await self.checkWiFiPresence(searching: searching)
                    searching = false
                    if self.settings.wifiButton, !self.hasYieldedWiFiButton,
                        await self.waitForWiFiButton() {
                        pause = .seconds(1)
                    }
                }
                try? await Task.sleep(for: pause)
            }
        }
    }

    private func checkWiFiPresence(searching: Bool) async {
        guard let saved = settings.wifiScanner else { return }
        if wifiScanner != nil, await WiFiScanner.shared.isHolding(saved.mac) { return }
        let found = await saved.locate(searching: searching)
        guard !Task.isCancelled, !isBusy, usesWiFi, settings.wifiScanner?.mac == saved.mac
        else { return }
        noteWiFiScanner(found)
        status = found == nil ? .noScanner : .idle
    }

    // MARK: - The Scan button

    /// Holds the scanner until its button is pressed, and then scans. True
    /// when it's worth waiting again right away: after that, or when the wait
    /// was only interrupted.
    private func waitForWiFiButton() async -> Bool {
        guard let scanner = wifiScanner, !isBusy, !Task.isCancelled else { return false }
        let stop = CancelFlag()
        wifiButtonStop = stop
        defer { if wifiButtonStop === stop { wifiButtonStop = nil } }
        do {
            let pressed = try await WiFiScanner.shared.waitForButton(
                on: scanner, password: WiFiPassword.read(for: scanner.mac), until: stop)
            guard pressed, !isBusy, !Task.isCancelled else { return true }
            onHardwareScanStarted?()
            await scan()
            onHardwareScanFinished?()
            return true
        } catch WiFiError.takenOver {
            hasYieldedWiFiButton = true
        } catch WiFiError.busy {
            // In use elsewhere; it's asked for again in a while.
        } catch WiFiError.poweredOff {
            noteWiFiScanner(nil)
            if !isBusy { status = .noScanner }
        } catch {
            if !isBusy, !Task.isCancelled { lastError = error.localizedDescription }
        }
        return false
    }

    private func stopWaitingForWiFiButton() {
        wifiButtonStop?.cancel()
        wifiButtonStop = nil
    }

    // MARK: - Scanning

    func scanOverWiFi(
        startingAtPage index: Int, onEvent: @escaping @Sendable (BatchEvent) -> Void
    ) async throws -> BatchResult {
        guard let scanner = wifiScanner else { throw WiFiError.noAnswer }
        hasYieldedWiFiButton = false
        return try await WiFiScanner.shared.scanBatch(
            on: scanner, password: WiFiPassword.read(for: scanner.mac), settings: settings,
            startingAtPage: index, keepingHold: settings.wifiButton && !isWiFiPaused,
            onEvent: onEvent)
    }

    // MARK: - An app in the background

    /// Lets the scanner go: a suspended app can't keep it reserved, and it
    /// would only be in others' way.
    func pauseWiFi() async {
        guard !isWiFiPaused else { return }
        isWiFiPaused = true
        configureWiFi()
        await WiFiScanner.shared.endSession()
    }

    func resumeWiFi() {
        guard isWiFiPaused else { return }
        isWiFiPaused = false
        configureWiFi()
    }
}
