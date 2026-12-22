import Foundation

/// Puts a scanner on a Wi-Fi network over USB (docs/PROTOCOL.md §8.11): what
/// it can see, what it is joined to, and joining another.
///
/// The scanner's settings hold its network's password, and hand it to anyone
/// who asks over USB. It is only ever passed back to the scanner here, as it
/// came; it isn't decoded, shown or logged.
nonisolated enum NetworkSetup {
    /// A network the scanner sees.
    struct Network: Sendable, Hashable, Identifiable {
        var name: String
        var authentication = "WPA2"
        var cipher = "AES"
        /// Signal strength in dBm.
        var signal = 0

        var id: String { name }
        var isOpen: Bool { authentication == "OPEN" }
        /// Whether joining it needs no more than a password.
        var isSupported: Bool { ["WPA2", "WPA", "MIX", "OPEN"].contains(authentication) }
    }

    /// The scanner's side of the connection.
    struct State: Sendable, Equatable {
        var scannerName: String
        /// The network it is set up for, joined or not.
        var network: String
        /// nil until the network has given it one.
        var address: IPv4Address?
        /// Its Wi-Fi hardware address, as text.
        var mac: String
    }

    /// A network as the scanner keeps it, its password still encoded.
    struct Credentials: Sendable, Equatable {
        var network: Network
        var encodedPassword: Data
    }

    /// The differences between the two models.
    struct Model: Sendable {
        let passwordKey: [UInt8]
        /// The iX1300 starts as an access point of its own until told to be
        /// a client instead.
        let needsClientMode: Bool

        static let iX500 = Model(
            passwordKey: Array(
                "aQweSrTywuIoppAsFdfGuhjkslZxCcvBAnmqNweRstyuNiopaAsdPfghajKlPzxc".utf8),
            needsClientMode: false)
        static let iX1300 = Model(
            passwordKey: Array("pFusCANsNapFiPfu".utf8), needsClientMode: true)

        init?(productID: Int) {
            switch productID {
            case 0x132B: self = .iX500
            case 0x162C: self = .iX1300
            default: return nil
            }
        }

        private init(passwordKey: [UInt8], needsClientMode: Bool) {
            self.passwordKey = passwordKey
            self.needsClientMode = needsClientMode
        }

        /// Three decimal digits for each character of the password.
        func encoded(password: String) -> Data {
            var digits = ""
            for (index, byte) in password.utf8.enumerated() {
                let value = Int(byte) + 11 + Int(passwordKey[index % passwordKey.count])
                digits += String(format: "%03d", value)
            }
            return Data(digits.utf8)
        }
    }

    enum Operation: UInt32 {
        case version = 0x0A
        case settingsLength = 0x01
        case settings = 0x02
        case networks = 0x06
        case state = 0x07
        case join = 0x1006
        case startupMode = 0x1106
    }

    /// Why `password` can't be the one of `network`, or nil if it could be.
    static func problem(withPassword password: String, for network: Network) -> SetupError? {
        guard !network.isOpen else { return nil }
        let bytes = Array(password.utf8)
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return .invalidPassword }
        if bytes.count == 64 {
            return password.allSatisfy(\.isHexDigit) ? nil : .invalidPassword
        }
        return (8...63).contains(bytes.count) ? nil : .invalidPassword
    }

    enum SetupError: Error, LocalizedError, Equatable {
        case notSupported
        case wifiSwitchedOff
        case refused(UInt8)
        case failed(operation: UInt32, result: UInt32)
        case noAnswer
        case invalidName
        case invalidPassword
        /// The password was wrong. `restored` when the scanner is back on the
        /// network it was on before; nil when there was none.
        case wrongPassword(restored: Bool?)
        case noAddress

        var errorDescription: String? {
            switch self {
            case .notSupported: "Cendatur can't set up Wi-Fi on this model"
            case .wifiSwitchedOff:
                "The scanner's Wi-Fi is off. Turn on the Wi-Fi switch on its back and try again."
            case .refused:
                "The scanner refused to be set up. Turn it off and on again, then try again."
            case .failed(_, let result):
                String(format: "The scanner couldn't do that (result %x)", result)
            case .noAnswer: "The scanner stopped answering"
            case .invalidName: "That isn't a network name the scanner can use"
            case .invalidPassword: "A Wi-Fi password has 8 to 63 letters, digits or symbols"
            case .wrongPassword(let restored):
                switch restored {
                case nil: "The scanner couldn't join. Check the password."
                case true?:
                    "The scanner couldn't join, so it's back on its previous network. "
                        + "Check the password."
                case false?:
                    "The scanner couldn't join, and couldn't return to its previous network. "
                        + "Check the password."
                }
            case .noAddress:
                "The scanner joined the network, but the network gave it no address"
            }
        }
    }

    // MARK: - Messages

    static func command(_ operation: UInt32, payload: Data, dataLength: Int) -> Data {
        var parameters = Data(count: 20)
        let size = payload.count + 16
        parameters[0] = UInt8(size >> 8)
        parameters[1] = UInt8(size & 0xFF)
        for byte in 0..<4 {
            parameters[4 + byte] = UInt8(truncatingIfNeeded: operation >> (8 * byte))
            parameters[16 + byte] = UInt8(truncatingIfNeeded: dataLength >> (8 * byte))
        }
        return ScannerCommands.diagnosticCommand(
            "SETUP NET CMD", parameters: [UInt8](parameters + payload))
    }

    static func joinPayload(_ credentials: Credentials) throws -> Data {
        let name = Data(credentials.network.name.utf8)
        guard (1...32).contains(name.count), !name.contains(0) else { throw SetupError.invalidName }
        guard credentials.encodedPassword.count <= 192 else { throw SetupError.invalidPassword }
        var payload = Data(count: 248)
        payload.replaceSubrange(0..<name.count, with: name)
        for (offset, text) in [
            (36, credentials.network.authentication), (44, credentials.network.cipher),
        ] {
            let bytes = Data(text.utf8.prefix(7))
            payload.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
        payload.replaceSubrange(
            52..<52 + credentials.encodedPassword.count, with: credentials.encodedPassword)
        return payload
    }

    static func networks(in data: Data) -> [Network] {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return [] }
        let count = min(Int(littleEndian(bytes, 0)), (bytes.count - 8) / 60)
        var strongest: [String: Network] = [:]
        for index in 0..<max(count, 0) {
            let entry = 8 + index * 60
            let network = Network(
                name: text(bytes, entry, 36), authentication: text(bytes, entry + 36, 8),
                cipher: text(bytes, entry + 44, 8),
                signal: Int(Int32(bitPattern: littleEndian(bytes, entry + 52))))
            // A hidden network has no name to join it by.
            guard !network.name.isEmpty else { continue }
            if let known = strongest[network.name], known.signal >= network.signal { continue }
            strongest[network.name] = network
        }
        return strongest.values.sorted { ($0.signal, $1.name) > ($1.signal, $0.name) }
    }

    static func state(in data: Data) -> State? {
        let bytes = [UInt8](data)
        guard bytes.count >= 440 else { return nil }
        let address = IPv4Address(text(bytes, 424, 16))
        return State(
            scannerName: text(bytes, 0, 65), network: text(bytes, 184, 33),
            address: address?.value == 0 ? nil : address, mac: text(bytes, 304, 17))
    }

    /// The network in the scanner's settings file, ready to be sent back.
    static func credentials(inSettings data: Data) -> Credentials? {
        var section = ""
        var values: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") {
                section = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            } else if section == "wlan", let equals = line.firstIndex(of: "=") {
                let key = line[..<equals].trimmingCharacters(in: .whitespaces)
                // A name may begin or end with a space, so values stay as they are.
                values[key] = String(line[line.index(after: equals)...])
            }
        }
        guard let name = values["Essid"], !name.isEmpty,
            let authentication = values["ApAuth"], !authentication.isEmpty,
            let cipher = values["ApCiphers"], let password = values["SecKey"]
        else { return nil }
        return Credentials(
            network: Network(name: name, authentication: authentication, cipher: cipher),
            encodedPassword: Data(password.utf8))
    }

    private static func littleEndian(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    private static func text(_ bytes: [UInt8], _ offset: Int, _ length: Int) -> String {
        String(decoding: bytes[offset..<offset + length].prefix { $0 != 0 }, as: UTF8.self)
    }

    // MARK: - A session

    /// Between "start" and "end", the scanner takes setup commands.
    struct Session<Link: ScannerLink> {
        let link: Link
        let model: Model
        /// How long to wait before asking a busy scanner again.
        var interval: TimeInterval = 0.5

        /// Runs `body` in a session, and ends it whatever comes of it.
        func run<Result>(_ body: () throws -> Result) throws -> Result {
            _ = try send(cdb: ScannerCommands.testUnitReady())
            switch try plain("SETUP NET START") {
            case 0x00: break
            case 0x81: throw SetupError.wifiSwitchedOff
            case let answer: throw SetupError.refused(answer)
            }
            defer { _ = try? plain("SETUP NET END") }
            return try body()
        }

        private func send(cdb: [UInt8], dataOut: Data? = nil, dataIn: Int = 0) throws -> Data {
            let (status, data) = try link.send(cdb: cdb, dataOut: dataOut, dataIn: dataIn)
            if status == .checkCondition,
                case .other(let key, let asc, let ascq) = try NativeScanner.sense(link), key > 0x01 {
                throw ScanError.scannerError(key: key, asc: asc, ascq: ascq)
            }
            return data
        }

        private func plain(_ name: String) throws -> UInt8 {
            let command = ScannerCommands.diagnosticCommand(name)
            _ = try send(
                cdb: ScannerCommands.sendDiagnostic(parameterLength: command.count),
                dataOut: command)
            let answer = try send(
                cdb: ScannerCommands.readDiagnostic(allocationLength: 1), dataIn: 1)
            guard let byte = answer.first else { throw SetupError.noAnswer }
            return byte
        }

        /// One setup command, asked after until the scanner has done it.
        func perform(
            _ operation: Operation, payload: Data = Data(), replyLength: Int = 0,
            patience: TimeInterval = 20
        ) throws -> Data {
            let command = NetworkSetup.command(
                operation.rawValue, payload: payload,
                // Asking for the settings' length is the exception: it declares none.
                dataLength: operation == .settingsLength
                    ? 0 : payload.isEmpty ? replyLength : payload.count)
            _ = try send(
                cdb: ScannerCommands.sendDiagnostic(parameterLength: command.count),
                dataOut: command)
            for _ in 0...Int(patience / 0.5) {
                let reply = [UInt8](
                    try send(
                        cdb: ScannerCommands.readDiagnostic(allocationLength: 20 + replyLength),
                        dataIn: 20 + replyLength))
                guard reply.count >= 20 else { throw SetupError.noAnswer }
                if reply[0] == 0x01 {
                    Thread.sleep(forTimeInterval: interval)
                    continue
                }
                guard reply[0] == 0, littleEndian(reply, 4) == operation.rawValue else {
                    throw SetupError.failed(
                        operation: operation.rawValue, result: UInt32(reply[0]))
                }
                let result = littleEndian(reply, 8)
                guard result == 0 else {
                    throw SetupError.failed(operation: operation.rawValue, result: result)
                }
                let length = min(Int(littleEndian(reply, 16)), reply.count - 20)
                return Data(reply[20..<20 + length])
            }
            throw SetupError.noAnswer
        }

        func version() throws -> String {
            let data = try perform(.version, replyLength: 16)
            return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        }

        func state() throws -> State {
            guard let state = NetworkSetup.state(in: try perform(.state, replyLength: 560)) else {
                throw SetupError.noAnswer
            }
            return state
        }

        func networks() throws -> [Network] {
            NetworkSetup.networks(in: try perform(.networks, replyLength: 1928))
        }

        /// The network the scanner is set up for now. nil for none, or for a
        /// model that keeps its settings some other way.
        func currentCredentials() -> Credentials? {
            guard let answer = try? perform(.settingsLength, replyLength: 4), answer.count == 4
            else { return nil }
            let length = Int(littleEndian([UInt8](answer), 0))
            guard (1...0xF000).contains(length),
                let settings = try? perform(.settings, replyLength: length)
            else { return nil }
            return NetworkSetup.credentials(inSettings: settings)
        }

        /// Joins a network, going back to the one before if the password is
        /// wrong: the scanner keeps whatever it was given last, right or not.
        func join(_ credentials: Credentials) throws -> State {
            let payload = try joinPayload(credentials)
            let previous = currentCredentials()
            do {
                _ = try perform(.join, payload: payload, patience: 45)
            } catch SetupError.failed(_, 0x1000) {
                guard let previous, let payload = try? joinPayload(previous) else {
                    throw SetupError.wrongPassword(restored: nil)
                }
                let restored = (try? perform(.join, payload: payload, patience: 45)) != nil
                throw SetupError.wrongPassword(restored: restored)
            }
            if model.needsClientMode {
                _ = try perform(.startupMode, payload: Data(count: 4))
            }
            // The address comes a moment after the network does.
            for _ in 0..<40 {
                let state = try state()
                if state.address != nil { return state }
                Thread.sleep(forTimeInterval: interval)
            }
            throw SetupError.noAddress
        }
    }
}

// MARK: - The scanner on USB

extension NativeScanner {
    struct NetworkOverview: Sendable {
        var state: NetworkSetup.State
        /// nil when the model can't list them.
        var networks: [NetworkSetup.Network]?
    }

    private func networkSession() throws -> NetworkSetup.Session<USBTransport> {
        let transport = try claim()
        guard let model = NetworkSetup.Model(productID: transport.productID) else {
            throw NetworkSetup.SetupError.notSupported
        }
        return NetworkSetup.Session(link: transport, model: model)
    }

    /// Which network the scanner is on, and which it could be. Changes nothing.
    func readNetworks() throws -> NetworkOverview {
        let session = try networkSession()
        return try session.run {
            let state = try session.state()
            do {
                return NetworkOverview(state: state, networks: try session.networks())
            } catch NetworkSetup.SetupError.failed {
                return NetworkOverview(state: state, networks: nil)
            }
        }
    }

    func joinNetwork(_ network: NetworkSetup.Network, password: String) throws -> NetworkSetup.State {
        if let problem = NetworkSetup.problem(withPassword: password, for: network) { throw problem }
        let session = try networkSession()
        let encoded = network.isOpen ? Data() : session.model.encoded(password: password)
        return try session.run {
            try session.join(.init(network: network, encodedPassword: encoded))
        }
    }

    /// Joins the network the scanner is already set up for, which changes
    /// nothing: how DriverProbe tries joining. nil when there is none.
    func rejoinNetwork() throws -> NetworkSetup.State? {
        let session = try networkSession()
        return try session.run {
            guard let current = session.currentCredentials() else { return nil }
            return try session.join(current)
        }
    }
}
