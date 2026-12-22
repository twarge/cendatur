import Foundation

nonisolated enum WiFiError: Error, LocalizedError, Equatable {
    case noAnswer
    case unsupportedModel(String)
    case passwordNeeded
    case passwordWrong
    case busy
    /// An iX1300 no computer has been set up with, which won't take a scan
    /// until it has a host ID.
    case needsRegistration
    case refused(Int32)
    case poweredOff
    case takenOver

    var errorDescription: String? {
        switch self {
        case .noAnswer:
            "The scanner didn't answer. Check that it's switched on, that it's on the same "
                + "Wi-Fi network, and that Cendatur may use the local network."
        case .unsupportedModel(let model):
            "Cendatur can't scan from a \(model) over Wi-Fi"
        case .passwordNeeded: "The scanner wants its password"
        case .passwordWrong: "That isn't the scanner's password"
        case .busy:
            "Another device is using the scanner. If it's plugged in to a computer, unplug it there."
        case .needsRegistration: "The scanner hasn't been set up for Wi-Fi scanning yet"
        case .refused(let code): "The scanner turned the connection down (\(code))"
        case .poweredOff: "The scanner was switched off"
        case .takenOver: "Another device took over the scanner"
        }
    }
}

/// What the scanner knows this device by: a made-up hardware address, kept
/// so that a reservation left behind by a crash is still ours.
nonisolated enum WiFiClient {
    static let mac: Data = {
        let key = "wifiClientID"
        if let stored = UserDefaults.standard.data(forKey: key), stored.count == 6 {
            return stored
        }
        var bytes = (0..<6).map { _ in UInt8.random(in: .min ... .max) }
        // Marked as assigned locally, and for a single device.
        bytes[0] = bytes[0] & 0xFC | 0x02
        let made = Data(bytes)
        UserDefaults.standard.set(made, forKey: key)
        return made
    }()
}

/// SCSI commands through the scanner's scan channel (docs/PROTOCOL.md §8.6).
nonisolated final class VENSLink: ScannerLink {
    private let connection: FrameConnection
    private let client: Data
    private let host: IPv4Address?
    private let recorder: TransferRecorder?

    /// A side can take this long to come: at 600 dpi the scanner is still
    /// scanning it when it's asked for.
    private static let timeout = Duration.seconds(60)

    init(to scanner: WiFiScannerInfo, client: Data, recorder: TransferRecorder? = nil) throws {
        connection = try FrameConnection(
            to: scanner.address, port: scanner.scanPort, timeout: .seconds(10))
        self.client = client
        host = scanner.model == .iX1300 ? scanner.localAddress : nil
        self.recorder = recorder
    }

    func send(cdb: [UInt8], dataOut: Data? = nil, dataIn: Int = 0) throws -> (
        status: CommandStatus, data: Data
    ) {
        let frame = VENS.scsi(
            client: client, host: host, cdb: cdb, dataOut: dataOut, dataIn: dataIn)
        let deadline = ContinuousClock.now + Self.timeout
        while true {
            let started = ContinuousClock.now
            do {
                let reply = try connection.exchange(frame, timeout: Self.timeout)
                let answer = try VENS.scsiReply(reply)
                record(cdb, dataOut, dataIn, answer.data, header: reply, started: started)
                guard answer.status == .other(8), ContinuousClock.now < deadline else {
                    return answer
                }
                usleep(100_000)  // busy: ask again
            } catch {
                record(cdb, dataOut, dataIn, Data(), header: nil, started: started, error: error)
                throw error
            }
        }
    }

    /// Sends a command that has to succeed.
    @discardableResult
    func expect(
        _ step: String, _ cdb: [UInt8], dataOut: Data? = nil, dataIn: Int = 0
    ) throws -> Data {
        let (status, data) = try send(cdb: cdb, dataOut: dataOut, dataIn: dataIn)
        switch status {
        case .good:
            return data
        case .checkCondition:
            if case .other(let key, let asc, let ascq) = try sense() {
                // Medium error: something about the paper, which has words of
                // its own.
                if key == 0x03 { throw ScanError.scannerError(key: key, asc: asc, ascq: ascq) }
                throw ScanError.unexpectedStatus(
                    String(
                        format: "The scanner didn't accept “%@” (sense %02x/%02x/%02x)",
                        step, key, asc, ascq))
            }
            return data
        case .other(let byte):
            throw ScanError.unexpectedStatus(
                String(format: "Unexpected answer to “%@” (status %02x)", step, byte))
        }
    }

    func sense() throws -> ScannerCommands.SenseVerdict {
        let (_, data) = try send(cdb: ScannerCommands.requestSense(), dataIn: 18)
        guard let verdict = ScannerCommands.parseSense(data) else {
            throw ScanError.unexpectedStatus("could not read scanner status")
        }
        return verdict
    }

    func close() {
        connection.close()
    }

    private func record(
        _ cdb: [UInt8], _ dataOut: Data?, _ requested: Int, _ received: Data, header: Data?,
        started: ContinuousClock.Instant, error: Error? = nil
    ) {
        guard let recorder else { return }
        // Reports show a status packet, which over USB has the status byte at 9.
        var status = Data()
        if let byte = header?.uint32(at: 12) {
            status = Data(count: 13)
            status[9] = UInt8(truncatingIfNeeded: byte)
        }
        recorder.record(
            cdb: cdb, dataOut: dataOut, requested: requested, received: received,
            statusPacket: status, error: error, elapsed: .now - started)
    }
}

/// The scanner reserved for this device, from admission to `release`. The
/// scanner lets a reservation lapse unless it keeps hearing from its holder.
nonisolated final class WiFiSession {
    let scanner: WiFiScannerInfo
    private let client: Data
    private let recorder: TransferRecorder?
    private let notices: DatagramSocket
    private let keepAlive: Task<Void, Never>
    private var lastNotice: UInt8?

    /// Reserves the scanner, or says why it can't be had.
    init(
        with scanner: WiFiScannerInfo, as admission: VENS.Admission, password: String?,
        client: Data = WiFiClient.mac, recorder: TransferRecorder? = nil
    ) throws {
        let notices = try DatagramSocket()
        let request = try VENS.reserve(
            client: client, host: scanner.localAddress, interfaceVersion: scanner.interfaceVersion,
            admission: admission, password: password, noticePort: notices.port)

        var admittance = VENS.admittance(from: try Self.control(scanner, request))
        if admittance == .busy {
            // It also says so for a moment after someone else lets go.
            usleep(1_000_000)
            admittance = VENS.admittance(from: try Self.control(scanner, request))
        }
        switch admittance {
        case .admitted: break
        case .passwordMissing: throw WiFiError.passwordNeeded
        case .passwordWrong: throw WiFiError.passwordWrong
        case .busy: throw WiFiError.busy
        case .hostUnknown: throw WiFiError.needsRegistration
        case .refused(let code): throw WiFiError.refused(code)
        }

        self.scanner = scanner
        self.client = client
        self.recorder = recorder
        self.notices = notices
        keepAlive = Task.detached(priority: .utility) {
            guard let socket = try? DatagramSocket() else { return }
            let beat = VENS.probe(
                .keepAlive, from: scanner.localAddress, client: client, replyPort: socket.port)
            while !Task.isCancelled {
                socket.send(beat, to: scanner.address, port: scanner.discoveryPort)
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    deinit { keepAlive.cancel() }

    /// Reserves the scanner in whichever way its model allows without a
    /// computer having to vouch for this device over USB (§8.5).
    static func admitted(
        by scanner: WiFiScannerInfo, password: String?, recorder: TransferRecorder? = nil
    ) throws -> WiFiSession {
        switch scanner.model {
        case .iX500:
            guard let password = password ?? scanner.factoryPassword else {
                throw WiFiError.passwordNeeded
            }
            return try WiFiSession(
                with: scanner, as: .password, password: password, recorder: recorder)
        case .iX1300:
            if scanner.hasPassword == true, password == nil { throw WiFiError.passwordNeeded }
            if let hostID = try registeredHostID(of: scanner, recorder: recorder) {
                return try WiFiSession(
                    with: scanner, as: .paired(hostID: hostID), password: password,
                    recorder: recorder)
            }
            do {
                return try WiFiSession(
                    with: scanner, as: .password, password: password, recorder: recorder)
            } catch WiFiError.refused {
                throw WiFiError.needsRegistration
            }
        case nil:
            throw WiFiError.unsupportedModel(scanner.modelName)
        }
    }

    /// The host ID in an iX1300's table, which it tells anyone who asks; nil
    /// when it has none.
    static func registeredHostID(
        of scanner: WiFiScannerInfo, recorder: TransferRecorder? = nil
    ) throws -> Data? {
        let link = try VENSLink(to: scanner, client: WiFiClient.mac, recorder: recorder)
        defer { link.close() }
        let status = try link.expect(
            "hardware status", ScannerCommands.hardwareStatus(allocationLength: 0x30),
            dataIn: 0x30)
        guard status.count >= 0x28 else { return nil }
        let hostID = Data([UInt8](status)[0x20..<0x28])
        return hostID.allSatisfy { $0 == 0xFF } || hostID.allSatisfy { $0 == 0 } ? nil : hostID
    }

    /// Gives an iX1300 that has no host ID one of its own. Leaves a scanner
    /// that has one alone: registering would shut out the computer it's for.
    static func register(
        with scanner: WiFiScannerInfo, password: String?, recorder: TransferRecorder? = nil
    ) throws {
        guard try registeredHostID(of: scanner, recorder: recorder) == nil else { return }
        let hostID = Data((0..<8).map { _ in UInt8.random(in: 1...0xFE) })
        let session = try WiFiSession(
            with: scanner, as: .registering(hostID: hostID), password: password,
            recorder: recorder)
        defer { session.release() }
        let link = try session.openLink()
        defer { link.close() }
        let answer = try link.expect(
            "register", WiFiJob.registerHost, dataOut: hostID + Data(count: 8), dataIn: 2)
        guard let result = answer.first, result & 0x7F == 0 else {
            throw WiFiError.needsRegistration
        }
    }

    func openLink() throws -> VENSLink {
        try VENSLink(to: scanner, client: client, recorder: recorder)
    }

    /// The next notice from the scanner, each one once.
    func nextNotice(within time: Duration) -> VENS.Notice.Event? {
        guard let (data, sender) = notices.receive(within: time), sender == scanner.address,
            let notice = VENS.Notice(data), notice.counter != lastNotice
        else { return nil }
        lastNotice = notice.counter
        return notice.event
    }

    func release() {
        abandon()
        // Not worth a long wait: if the scanner is gone, there's nothing to let go.
        _ = try? Self.control(scanner, VENS.release(client: client), timeout: .seconds(3))
    }

    /// Stops keeping the reservation alive, so that it lapses on its own.
    func abandon() {
        keepAlive.cancel()
    }

    private static func control(
        _ scanner: WiFiScannerInfo, _ request: Data, timeout: Duration = .seconds(10)
    ) throws -> Data {
        let connection = try FrameConnection(
            to: scanner.address, port: scanner.controlPort, timeout: timeout)
        defer { connection.close() }
        return try connection.exchange(request, timeout: timeout)
    }
}
