import CoreGraphics
import Foundation

/// Scans over Wi-Fi (docs/PROTOCOL.md §8), with the same events and results
/// as `NativeScanner` gives over USB.
///
/// Everything blocking happens inside this actor, which has a queue of its
/// own so that waiting for the scanner doesn't hold up other tasks.
actor WiFiScanner {
    static let shared = WiFiScanner()

    private let queue = DispatchSerialQueue(label: "com.twarge.cendatur.wifi")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    nonisolated let cancelFlag = CancelFlag()

    /// Held between scans only while waiting for the scanner's button.
    private var session: WiFiSession?
    /// Notes every exchange with the scanner, when there is one.
    private var recorder: TransferRecorder?

    func setRecorder(_ recorder: TransferRecorder?) {
        self.recorder = recorder
    }

    // MARK: - Getting in

    /// Whether the scanner takes this device, with this password. Changes
    /// nothing on the scanner.
    func checkIn(with scanner: WiFiScannerInfo, password: String?) throws {
        endSession()
        try WiFiSession.admitted(by: scanner, password: password, recorder: recorder).release()
    }

    /// Sets up an iX1300 that has never been set up with anything.
    func register(with scanner: WiFiScannerInfo, password: String?) throws {
        endSession()
        try WiFiSession.register(with: scanner, password: password, recorder: recorder)
        try checkIn(with: scanner, password: password)
    }

    func isHolding(_ mac: Data) -> Bool {
        session?.scanner.mac == mac
    }

    /// Lets the scanner go, for other devices to use.
    func endSession() {
        session?.release()
        session = nil
    }

    private func enterSession(
        with scanner: WiFiScannerInfo, password: String?
    ) throws -> WiFiSession {
        if let session, session.scanner.mac == scanner.mac { return session }
        endSession()
        let entered = try WiFiSession.admitted(
            by: scanner, password: password, recorder: recorder)
        session = entered
        return entered
    }

    // MARK: - The Scan button

    /// Holds the scanner until its button is pressed; false when `stopped`
    /// first. The reservation stays, for the scan that follows.
    func waitForButton(
        on scanner: WiFiScannerInfo, password: String?, until stopped: CancelFlag
    ) throws -> Bool {
        guard !stopped.isCancelled else { return false }
        let session = try enterSession(with: scanner, password: password)
        while !stopped.isCancelled {
            switch session.nextNotice(within: .milliseconds(250)) {
            case .scanButton:
                return true
            case .poweringOff:
                endSession()
                throw WiFiError.poweredOff
            case .taken:
                // Someone else's now; there is nothing left to release.
                session.abandon()
                self.session = nil
                throw WiFiError.takenOver
            case .other, nil:
                break
            }
        }
        return false
    }

    // MARK: - Scanning

    /// Scans sheets until the scanner has no more.
    ///
    /// - Parameter keepingHold: stay reserved afterwards, to go on waiting
    ///   for the button.
    func scanBatch(
        on scanner: WiFiScannerInfo, password: String?, settings: ScanSettings,
        startingAtPage firstPageIndex: Int, keepingHold: Bool = false,
        onEvent: @escaping @Sendable (BatchEvent) -> Void
    ) throws -> BatchResult {
        cancelFlag.reset()
        guard let model = scanner.model else {
            throw WiFiError.unsupportedModel(scanner.modelName)
        }
        let session = try enterSession(with: scanner, password: password)
        var job = WiFiJob(model: model, settings: settings)
        let kept: [ScannerCommands.Window] =
            switch settings.source {
            case .duplex: [.front, .back]
            case .front: [.front]
            case .back: [.back]
            }

        var link = try holding(session) { try session.openLink() }
        var pagesScanned = 0
        var jobStarted = false
        let outcome = Result {
            let paper = try PaperPath(link)
            guard paper.isLoaded else { return true }
            job.isFrontSlot = model == .iX1300 && paper.isInFrontSlot

            jobStarted = true
            try start(job, on: link)
            var sheet = 0
            while !cancelFlag.isCancelled {
                if sheet == WiFiJob.sheetLimit {
                    guard finish(job, on: &link, of: session) else {
                        throw ScanError.unexpectedStatus("The scanner didn't end the job")
                    }
                    try start(job, on: link)
                    sheet = 0
                }
                guard try feedSheet(on: link) else { return true }
                onEvent(.pageStarted(index: firstPageIndex + pagesScanned))
                guard let sides = try readSheet(sheet, of: job, on: link) else { return true }
                for (window, image) in sides where kept.contains(window) {
                    onEvent(.pageComplete(index: firstPageIndex + pagesScanned, image: image))
                    pagesScanned += 1
                }
                sheet += 1
            }
            return false
        }

        // However it ended, the scanner has to be left ready for the next job.
        let isFinished = !jobStarted || finish(job, on: &link, of: session)
        link.close()
        while session.nextNotice(within: .zero) != nil {}  // presses during the scan
        if !isFinished {
            // Releasing a scanner still in a job can leave it busy for good;
            // left alone, the reservation lapses.
            session.abandon()
            self.session = nil
        } else if case .failure = outcome {
            endSession()
        } else if !keepingHold {
            endSession()
        }
        return BatchResult(
            pagesScanned: pagesScanned, feederWasEmpty: try outcome.get() && pagesScanned == 0)
    }

    /// Runs `body`, letting the scanner go if it fails.
    private func holding<T>(_ session: WiFiSession, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            endSession()
            throw error
        }
    }

    /// Where the paper is, from the scanner's sensors (§8.6).
    private struct PaperPath {
        let isInFeeder: Bool
        let isAtSensor: Bool
        var isInFrontSlot: Bool { !isInFeeder && isAtSensor }
        let isLoaded: Bool

        init(_ link: VENSLink) throws {
            let status = [UInt8](
                try link.expect(
                    "hardware status", ScannerCommands.hardwareStatus(allocationLength: 0x20),
                    dataIn: 0x20))
            guard status.count > 4 else {
                throw ScanError.unexpectedStatus("could not read scanner status")
            }
            isInFeeder = status[3] & 0x80 == 0
            isAtSensor = status[2] & 0x80 != 0
            isLoaded = isInFeeder || isAtSensor
        }
    }

    private func start(_ job: WiFiJob, on link: VENSLink) throws {
        func startJob() throws {
            try link.expect("start job", WiFiJob.startJob, dataOut: Data(count: 8), dataIn: 8)
        }
        if job.model == .iX500 { try startJob() }
        try link.expect("cancel read", WiFiJob.cancelRead)
        try link.expect("scan area", WiFiJob.setWindow, dataOut: job.windowBlock)
        try link.expect("scan parameters", WiFiJob.setParameters, dataOut: job.parameterBlock)
        if job.model == .iX1300 { try startJob() }
    }

    /// Ends the job; false when the scanner couldn't be told.
    private func finish(
        _ job: WiFiJob, on link: inout VENSLink, of session: WiFiSession
    ) -> Bool {
        do {
            switch job.model {
            case .iX500:
                // Answered only on a connection of its own.
                link.close()
                link = try session.openLink()
            case .iX1300 where cancelFlag.isCancelled:
                // It has no way to stop with paper left in the feeder. This
                // runs the rest through unscanned, and leaves none inside.
                try link.expect("cancel read", WiFiJob.cancelRead)
                _ = try link.send(cdb: WiFiJob.feedSheet)
                let deadline = ContinuousClock.now + .seconds(60)
                while try PaperPath(link).isLoaded, ContinuousClock.now < deadline {
                    usleep(500_000)
                }
            case .iX1300:
                break
            }
            try link.expect("end job", WiFiJob.endJob)
            return true
        } catch {
            // The connection may be what failed: once more, on a new one.
            link.close()
            guard let fresh = try? session.openLink() else { return false }
            link = fresh
            return (try? link.expect("end job", WiFiJob.endJob)) != nil
        }
    }

    /// Feeds the next sheet; false when there is none. The scanner picks a
    /// sheet up while it sends the one before, so only this answer, and not
    /// the feeder's sensor, says that a stack is done.
    private func feedSheet(on link: VENSLink) throws -> Bool {
        let (status, _) = try link.send(cdb: WiFiJob.feedSheet)
        switch status {
        case .good: return true
        case .checkCondition: return try !isFeederEmpty(link.sense())
        case .other(let byte):
            throw ScanError.unexpectedStatus(
                String(format: "The scanner didn't feed the sheet (status %02x)", byte))
        }
    }

    /// Whether a refusal means only that there is no more paper. Throws for
    /// anything worse.
    private func isFeederEmpty(_ verdict: ScannerCommands.SenseVerdict) throws -> Bool {
        guard case .other(let key, let asc, let ascq) = verdict else { return false }
        if (key, asc, ascq) == (0x03, 0x80, 0x03) { return true }
        throw ScanError.scannerError(key: key, asc: asc, ascq: ascq)
    }

    /// Reads both sides of a sheet, which the scanner always scans; nil when
    /// it turns out there was no sheet. A side the scanner sends nothing for
    /// is left out.
    private func readSheet(
        _ sheet: Int, of job: WiFiJob, on link: VENSLink
    ) throws -> [(window: ScannerCommands.Window, image: CGImage)]? {
        var sides: [(window: ScannerCommands.Window, jpeg: Data, lines: Int?)] = []
        for (offset, window) in [ScannerCommands.Window.front, .back].enumerated() {
            let side = 2 * sheet + offset
            guard let jpeg = try readSide(side, window, of: job, on: link) else { return nil }
            // The iX1300 is asked about each side, the iX500 once for the sheet.
            let lines =
                job.model == .iX1300 || window == .back
                ? try sheetLines(side, window, on: link) : nil
            sides.append((window, jpeg, lines))
        }
        let sheetLines = sides.last?.lines
        return try sides.compactMap { window, jpeg, lines in
            guard !jpeg.isEmpty else { return nil }
            guard let image = job.page(from: jpeg, sheetLines: lines ?? sheetLines) else {
                throw ScanError.unexpectedStatus("The scanner sent a page that can't be read")
            }
            return (window, image)
        }
    }

    private func sheetLines(
        _ side: Int, _ window: ScannerCommands.Window, on link: VENSLink
    ) throws -> Int? {
        let (status, data) = try link.send(
            cdb: WiFiJob.readPixelSize(window, side: side), dataIn: 32)
        guard status == .good else {
            // Without it a page keeps its padding, which cropping takes off.
            if status == .checkCondition { _ = try link.sense() }
            return nil
        }
        return WiFiJob.sheetLines(from: data)
    }

    /// One side's JPEG; nil when there was no sheet to read.
    private func readSide(
        _ side: Int, _ window: ScannerCommands.Window, of job: WiFiJob, on link: VENSLink
    ) throws -> Data? {
        var jpeg = Data()
        var part = 0
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            let (status, data) = try link.send(
                cdb: job.readImage(window, side: side, part: part), dataIn: WiFiJob.readLength)

            func keep() throws {
                guard data.count > 2 else { return }
                guard data.first == UInt8(side & 0xFF) else {
                    throw ScanError.unexpectedStatus("The scanner sent pages out of order")
                }
                jpeg.append(data.dropFirst(2))
            }
            switch status {
            case .good:
                guard data.count > 2 else {
                    throw ScanError.unexpectedStatus("The scanner sent an empty page")
                }
                try keep()
                part += 1
            case .checkCondition:
                let verdict = try link.sense()
                switch verdict {
                case .endOfPage:
                    try keep()
                    return jpeg
                case .notReadyRetry:
                    usleep(100_000)
                case .other:
                    if try isFeederEmpty(verdict) { return nil }
                }
            case .other(let byte):
                throw ScanError.unexpectedStatus(
                    String(format: "The scanner stopped sending the page (status %02x)", byte))
            }
        }
        throw SocketError(code: ETIMEDOUT)
    }
}
