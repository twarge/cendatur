import Foundation

/// The bytes of the scanner's Wi-Fi protocol (docs/PROTOCOL.md §8), named
/// after the four letters every message carries. Values and functions only:
/// nothing here touches a socket.
nonisolated enum VENS {
    static let magic = Data("VENS".utf8)
    static let discoveryPort: UInt16 = 52217

    static let greetingLength = 16
    static let clientHeaderLength = 32
    static let replyHeaderLength = 40
    /// No reply comes near this; a length past it means the stream is lost.
    static let longestFrame = 0x40_0000

    enum Command: UInt32 {
        case scsi = 0x01
        case reserve = 0x11
        case release = 0x12
    }

    enum FormatError: Error, LocalizedError {
        case notVENS
        case badLength(Int)
        case passwordTooLong

        var errorDescription: String? {
            switch self {
            case .notVENS, .badLength: "The scanner sent something this app doesn't understand"
            case .passwordTooLong: "A scanner password has at most 16 characters"
            }
        }
    }

    // MARK: - Discovery (§8.2)

    enum Probe: UInt32 {
        case discover = 0
        case keepAlive = 1

        var flag: UInt16 { self == .discover ? 0x0010 : 0x1000 }
    }

    static func probe(
        _ kind: Probe, from host: IPv4Address, client: Data = Data(count: 6), replyPort: UInt16
    ) -> Data {
        var message = magic
        message.append(bigEndian: kind.rawValue)
        message.append(host.bytes)
        message.append(client)
        message.append(Data(count: 2))
        message.append(bigEndian: UInt32(replyPort))
        message.append(bigEndian: kind.flag)
        message.append(Data(count: 6))
        return message
    }

    // MARK: - Control channel (§8.3, §8.4)

    /// How a client asks to be let in.
    enum Admission: Equatable {
        /// The ID in the scanner's host table.
        case paired(hostID: Data)
        /// The scanner's password alone; the host table isn't consulted.
        case password
        /// To write this ID into a scanner that has none.
        case registering(hostID: Data)

        var mode: UInt32 {
            switch self {
            case .paired: 0
            case .password: 1
            case .registering: 2
            }
        }

        var hostID: Data {
            switch self {
            case .paired(let id), .registering(let id): id
            case .password: Data(count: 8)
            }
        }
    }

    static func reserve(
        client: Data, host: IPv4Address, interfaceVersion: UInt16, admission: Admission,
        password: String?, noticePort: UInt16, date: Date = .now, timeZone: TimeZone = .current
    ) throws -> Data {
        var body = Data(count: 96)
        body.put(interfaceVersion, at: 0)
        body[2] = 0x1E
        body.put(admission.mode, at: 4)
        if let password, !password.isEmpty {
            body.put(UInt32(1), at: 8)
            body.put(try encoded(password: password), at: 20)
        }
        body.put(host.bytes, at: 12)
        body.put(UInt32(noticePort), at: 16)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        body.put(UInt16(now.year ?? 0), at: 68)
        for (offset, value) in [now.month, now.day, now.hour, now.minute, now.second].enumerated() {
            body[70 + offset] = UInt8(value ?? 0)
        }
        body.put(admission.hostID, at: 76)
        if interfaceVersion > 3 {
            body.put(UInt32(bitPattern: Int32(-timeZone.secondsFromGMT(for: date))), at: 84)
        }
        return frame(.reserve, client: client, body: body)
    }

    static func release(client: Data) -> Data {
        frame(.release, client: client)
    }

    /// Obfuscation, not encryption: a fixed key added to each character.
    static func encoded(password: String) throws -> Data {
        let key = Array("pFusCANsNapFiPfu".utf8)
        let characters = Array(password.utf8)
        guard characters.count <= key.count else { throw FormatError.passwordTooLong }
        let digits = zip(key, characters)
            .map { String(format: "%03d", Int($0) + Int($1) + 11) }
            .joined()
        return Data(digits.utf8)
    }

    enum Admittance: Equatable {
        case admitted
        case passwordMissing
        case passwordWrong
        case busy
        case hostUnknown
        case refused(Int32)
    }

    static func admittance(from reply: Data) -> Admittance {
        switch controlResult(from: reply) {
        case 0: .admitted
        case -2: .passwordMissing
        case -3: .passwordWrong
        case -4: .busy
        case -6, -7: .hostUnknown
        case let other: .refused(other)
        }
    }

    static func controlResult(from reply: Data) -> Int32 {
        Int32(bitPattern: reply.uint32(at: 8) ?? .max)
    }

    // MARK: - Scan channel (§8.6)

    static func scsi(
        client: Data, host: IPv4Address?, cdb: [UInt8], dataOut: Data?, dataIn: Int
    ) -> Data {
        var body = Data()
        body.append(bigEndian: UInt32(cdb.count))
        body.append(bigEndian: UInt32(dataIn))
        body.append(bigEndian: UInt32(dataOut?.count ?? 0))
        body.append(Data(count: 4))
        body.append(contentsOf: cdb)
        body.append(Data(count: 16 - cdb.count))
        if let dataOut { body.append(dataOut) }
        return frame(.scsi, client: client, host: host, body: body)
    }

    static func scsiReply(_ frame: Data) throws -> (status: CommandStatus, data: Data) {
        guard frame.count >= replyHeaderLength, let status = frame.uint32(at: 12) else {
            throw FormatError.badLength(frame.count)
        }
        return (
            CommandStatus(byte: UInt8(truncatingIfNeeded: status)),
            Data(frame.dropFirst(replyHeaderLength)))
    }

    // MARK: - Frames

    private static func frame(
        _ command: Command, client: Data, host: IPv4Address? = nil, body: Data = Data()
    ) -> Data {
        var message = Data()
        message.append(bigEndian: UInt32(clientHeaderLength + body.count))
        message.append(magic)
        message.append(bigEndian: command.rawValue)
        message.append(Data(count: 4))
        message.append(client)
        message.append(Data(count: 2))
        message.append(host?.bytes ?? Data(count: 4))
        message.append(Data(count: 4))
        message.append(body)
        return message
    }

    /// The whole length of a frame from the scanner, from its first 8 bytes.
    static func frameLength(_ head: Data) throws -> Int {
        guard head.count >= 8, Data(head.dropFirst(4).prefix(4)) == magic else {
            throw FormatError.notVENS
        }
        let length = Int(head.uint32(at: 0) ?? 0)
        guard (greetingLength...longestFrame).contains(length) else {
            throw FormatError.badLength(length)
        }
        return length
    }

    // MARK: - Notices (§8.10)

    struct Notice: Equatable {
        enum Event: Equatable {
            case scanButton
            case poweringOff
            /// Another host took the scanner, and the reservation with it.
            case taken
            case other(UInt32)
        }

        let event: Event
        /// The same on all three copies of one notice.
        let counter: UInt8

        init?(_ data: Data) {
            guard data.count >= 48, Data(data.dropFirst(4).prefix(4)) == VENS.magic,
                let code = data.uint32(at: 8)
            else { return nil }
            event =
                switch code {
                case 0x01: .scanButton
                case 0x10: .poweringOff
                case 0x11: .taken
                default: .other(code)
                }
            counter = data[data.startIndex + 16]
        }
    }
}

// MARK: - Scanners that answered

/// A model whose Wi-Fi job this app knows how to run.
nonisolated enum WiFiModel: String, Codable, Sendable {
    case iX500
    case iX1300

    init?(announced name: String) {
        if name.hasPrefix("ScanSnap iX500") {
            self = .iX500
        } else if name.hasPrefix("ScanSnap iX1300") {
            self = .iX1300
        } else {
            return nil
        }
    }
}

/// A scanner's answer to a discovery probe, and how this device reaches it.
nonisolated struct WiFiScannerInfo: Sendable, Equatable, Identifiable {
    let address: IPv4Address
    /// This device's address on the route to the scanner.
    let localAddress: IPv4Address
    /// Where it answered, and hears keep-alives.
    let discoveryPort: UInt16
    let interfaceVersion: UInt16
    let scanPort: UInt16
    let controlPort: UInt16
    let mac: Data
    /// The name the scanner gives itself: from the factory, its short model
    /// name and serial number.
    let name: String
    let modelName: String
    /// nil when the scanner doesn't say; the iX500 always wants one.
    let hasPassword: Bool?
    let isInUseOverUSB: Bool

    var id: Data { mac }
    /// nil for a scanner that speaks this protocol but whose scan job isn't
    /// known.
    var model: WiFiModel? { WiFiModel(announced: modelName) }

    /// The password the iX500 leaves the factory with: the end of its serial
    /// number, which a scanner that hasn't been renamed announces.
    var factoryPassword: String? {
        guard model == .iX500,
            let match = name.wholeMatch(of: /iX500-([A-Z0-9]{4,})/),
            match.1.contains(where: \.isNumber)
        else { return nil }
        return String(match.1.suffix(4))
    }

    init?(
        _ reply: Data, from sender: IPv4Address, localAddress: IPv4Address,
        discoveryPort: UInt16 = VENS.discoveryPort
    ) {
        guard reply.count >= 132, reply.prefix(4) == VENS.magic,
            let version = reply.uint16(at: 8), let passwordFlag = reply.uint32(at: 12),
            let scanPort = reply.uint32(at: 20).flatMap(UInt16.init(exactly:)), scanPort != 0,
            let controlPort = reply.uint32(at: 24).flatMap(UInt16.init(exactly:)), controlPort != 0,
            let state = reply.uint32(at: 36)
        else { return nil }
        let bytes = [UInt8](reply)
        // Nothing authenticates a reply; at least it should be the sender's own.
        guard Data(bytes[16..<20]) == sender.bytes else { return nil }

        func text(_ range: Range<Int>) -> String {
            String(decoding: bytes[range].prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
        address = sender
        self.localAddress = localAddress
        self.discoveryPort = discoveryPort
        interfaceVersion = version
        self.scanPort = scanPort
        self.controlPort = controlPort
        mac = Data(bytes[28..<34])
        name = text(40..<104)
        modelName = text(104..<120)
        hasPassword = passwordFlag == .max ? nil : passwordFlag != 0
        isInUseOverUSB = state & 0xFF == 2
    }
}

// MARK: - Addresses and bytes

nonisolated struct IPv4Address: Sendable, Hashable, Codable, CustomStringConvertible {
    let value: UInt32

    init(value: UInt32) {
        self.value = value
    }

    /// Dotted decimal, exactly four parts.
    init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard part.allSatisfy(\.isNumber), let byte = UInt8(part) else { return nil }
            value = value << 8 | UInt32(byte)
        }
        self.value = value
    }

    static let loopback = IPv4Address(value: 0x7F00_0001)

    var bytes: Data {
        var data = Data()
        data.append(bigEndian: value)
        return data
    }

    var description: String {
        bytes.map(String.init).joined(separator: ".")
    }
}

nonisolated extension Data {
    mutating func append(bigEndian value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Overwrites the bytes at `offset`, counted from the start.
    mutating func put(_ value: some FixedWidthInteger, at offset: Int) {
        Swift.withUnsafeBytes(of: value.bigEndian) { put(Data($0), at: offset) }
    }

    mutating func put(_ bytes: Data, at offset: Int) {
        let start = startIndex + offset
        replaceSubrange(start..<start + bytes.count, with: bytes)
    }

    func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, count >= offset + 2 else { return nil }
        let start = startIndex + offset
        return UInt16(self[start]) << 8 | UInt16(self[start + 1])
    }

    func uint32(at offset: Int) -> UInt32? {
        guard let high = uint16(at: offset), let low = uint16(at: offset + 2) else { return nil }
        return UInt32(high) << 16 | UInt32(low)
    }
}
