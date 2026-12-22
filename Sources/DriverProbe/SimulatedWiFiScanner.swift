import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Synchronization

/// A Wi-Fi scanner in miniature, on real sockets: it answers discovery,
/// admits or refuses clients and serves sheets as docs/PROTOCOL.md §8 has it.
/// The tests run it on loopback, and `DriverProbe --simulate-wifi` runs it for
/// trying the apps without a scanner.
///
/// It is written from the spec, not from the driver, but it can only be as
/// right as the spec is.
nonisolated final class SimulatedWiFiScanner: Sendable {
    enum Model: Sendable { case iX500, iX1300 }

    struct Behavior: Sendable {
        var model: Model
        var name: String
        var password: String?
        /// iX1300: the ID in the host table.
        var hostID: Data?
        /// iX1300: whether a password alone gets a client in, which nobody
        /// has tried on a real one.
        var admitsMobileClients = true
        /// JPEGs per sheet, front then back; empty for a side with no image.
        var sheets: [[Data]] = []
        /// The length each sheet reports, when its JPEG is padded past it.
        var sheetLines: Int?
        var isHeldByAnother = false
        /// Image reads to answer "not ready" before each side.
        var waitsPerSide = 1
        /// Sent in pieces no longer than this.
        var longestPart = 0x30_0000 - 2
        /// Sense to answer instead of feeding this sheet.
        var jamAtSheet: Int?

        static func iX500(sheets: [[Data]] = []) -> Behavior {
            Behavior(
                model: .iX500, name: "iX500-A0XX010700", password: "0700", sheets: sheets)
        }

        static func iX1300(
            hostID: Data? = Data([1, 2, 3, 4, 5, 6, 7, 8]), sheets: [[Data]] = []
        ) -> Behavior {
            Behavior(
                model: .iX1300, name: "iX1300-A1BB002222", hostID: hostID, sheets: sheets)
        }
    }

    /// What clients did, for tests to check.
    struct Log: Sendable {
        var modes: [UInt32] = []
        var releases = 0
        var keepAlives = 0
        var opcodes: [UInt8] = []
        var window = Data()
        var parameters = Data()
        var jobs = 0
        /// Whether the job was ended on the connection that ran it.
        var endedOnJobConnection: Bool?
    }

    private struct State {
        var behavior: Behavior
        var log = Log()
        var holder: (mac: Data, address: sockaddr_in, noticePort: UInt16)?
        var fedSheets = 0
        var waits = 0
        var sent: [Int: Int] = [:]
        var sense: [UInt8] = []
        /// Connections are counted: a closed one's descriptor is used again.
        var connections = 0
        var jobConnection: Int?
        var isRegistering = false
        var notices: UInt8 = 0
    }

    let discoveryPort: UInt16
    private let scanPort: UInt16
    private let controlPort: UInt16
    private let descriptors: [Int32]
    private let state: Mutex<State>
    private let isStopped = Atomic<Bool>(false)

    static let mac = Data([0x02, 0x53, 0x49, 0x4D, 0x00, 0x01])

    var log: Log { state.withLock { $0.log } }

    /// Listens on loopback only, unless told to be on the network.
    init(_ behavior: Behavior, discoveryPort: UInt16 = 0) throws {
        state = Mutex(State(behavior: behavior))
        let discovery = try Self.listen(SOCK_DGRAM, port: discoveryPort)
        let scan = try Self.listen(SOCK_STREAM, port: 0)
        let control = try Self.listen(SOCK_STREAM, port: 0)
        self.discoveryPort = discovery.port
        scanPort = scan.port
        controlPort = control.port
        descriptors = [discovery.descriptor, scan.descriptor, control.descriptor]

        Self.run { [self] in answerProbes(discovery.descriptor) }
        // One at a time, as the scanner does: the next client waits its turn.
        Self.run { [self] in accept(scan.descriptor, serve: serveScan) }
        Self.run { [self] in accept(control.descriptor, serve: serveControl) }
    }

    func stop() {
        guard !isStopped.exchange(true, ordering: .relaxed) else { return }
        for descriptor in descriptors { close(descriptor) }
    }

    /// The last job is over and the feeder has nothing left in it.
    var isEmpty: Bool {
        state.withLock { $0.jobConnection == nil && $0.behavior.sheets.isEmpty }
    }

    func load(_ sheets: [[Data]]) {
        state.withLock {
            $0.behavior.sheets = sheets
            $0.fedSheets = 0
        }
    }

    /// Presses the Scan button: three copies of one notice to the holder.
    func pressButton() {
        sendNotice(event: 0x01)
    }

    func sendNotice(event: UInt32) {
        let (holder, counter) = state.withLock { state in
            state.notices += 1
            return (state.holder, state.notices)
        }
        guard let holder else { return }
        var notice = Data(count: 48)
        notice.write(UInt32(48), at: 0)
        notice.replaceSubrange(4..<8, with: Data("VENS".utf8))
        notice.write(event, at: 8)
        notice[16] = counter
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(descriptor) }
        var address = holder.address
        address.sin_port = holder.noticePort.bigEndian
        for _ in 0..<3 { Self.send(notice, on: descriptor, to: address) }
    }

    // MARK: - Discovery

    private func answerProbes(_ descriptor: Int32) {
        while !isStopped.load(ordering: .relaxed) {
            var buffer = [UInt8](repeating: 0, count: 256)
            var client = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &client) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count >= 0 else { return }
            let probe = Data(buffer.prefix(count))
            guard probe.count == 32, probe.prefix(4) == Data("VENS".utf8),
                probe[8..<12] != Data(count: 4)
            else { continue }

            if probe.read(at: 4) == 1 {
                let isHolder = state.withLock { state in
                    guard state.holder?.mac == Data(probe[12..<18]) else { return false }
                    state.log.keepAlives += 1
                    return true
                }
                if isHolder {
                    Self.send(
                        Data("VENS".utf8) + Data([0x80, 0x01, 0, 0, 0, 0, 0, 0]),
                        on: descriptor, to: client)
                }
            } else {
                Self.send(announcement(), on: descriptor, to: client)
            }
        }
    }

    private func announcement() -> Data {
        let (behavior, isHeld) = state.withLock { ($0.behavior, $0.holder != nil) }
        let isOld = behavior.model == .iX500
        var reply = Data(count: isOld ? 132 : 144)
        func put(_ text: String, at offset: Int) {
            reply.replaceSubrange(offset..<offset + text.utf8.count, with: Data(text.utf8))
        }
        put("VENS", at: 0)
        reply[9] = isOld ? 6 : 0x10
        reply.write(isOld ? .max : behavior.password == nil ? 0 : 1, at: 12)
        reply.replaceSubrange(16..<20, with: Data([127, 0, 0, 1]))
        reply.write(UInt32(scanPort), at: 20)
        reply.write(UInt32(controlPort), at: 24)
        reply.replaceSubrange(28..<34, with: Self.mac)
        reply.write(isHeld ? 3 : 1, at: 36)
        put(behavior.name, at: 40)
        put(isOld ? "ScanSnap iX500  " : "ScanSnap iX1300 ", at: 104)
        return reply
    }

    // MARK: - Control channel

    private func serveControl(_ connection: Int32, _ client: sockaddr_in) {
        guard let request = Self.receiveFrame(connection), let command = request.read(at: 8)
        else { return }
        let mac = Data(request[16..<22])
        let result: Int32
        switch command {
        case 0x11:
            result = admit(request, mac: mac, client: client)
        case 0x12:
            result = state.withLock { state in
                guard state.holder?.mac == mac else { return -1 }
                state.holder = nil
                state.isRegistering = false
                state.log.releases += 1
                return 0
            }
        default:
            return
        }
        var reply = Data(count: command == 0x11 ? 20 : 16)
        reply.write(UInt32(reply.count), at: 0)
        reply.replaceSubrange(4..<8, with: Data("VENS".utf8))
        reply.write(UInt32(bitPattern: result), at: 8)
        Self.sendAll(reply, on: connection)
    }

    private func admit(_ request: Data, mac: Data, client: sockaddr_in) -> Int32 {
        guard request.count >= 128, let mode = request.read(at: 36),
            let noticePort = request.read(at: 48)
        else { return -1 }
        let hostID = Data(request[108..<116])
        return state.withLock { state in
            state.log.modes.append(mode)
            if state.behavior.isHeldByAnother { return -4 }
            if let holder = state.holder, holder.mac != mac { return -4 }
            if let password = state.behavior.password {
                guard request.read(at: 40) == 1 else { return -2 }
                // §8.4, worked out here on its own.
                let expected = zip("pFusCANsNapFiPfu".utf8, password.utf8)
                    .map { String(format: "%03d", Int($0) + Int($1) + 11) }.joined()
                guard Data(request[52..<52 + expected.utf8.count]) == Data(expected.utf8),
                    request[52 + expected.utf8.count] == 0
                else { return -3 }
            }
            switch (state.behavior.model, mode) {
            case (.iX500, 1): break
            case (.iX500, _): return -7
            case (.iX1300, 0): guard hostID == state.behavior.hostID else { return -6 }
            case (.iX1300, 1): guard state.behavior.admitsMobileClients else { return -6 }
            case (.iX1300, _): state.isRegistering = true
            }
            state.holder = (mac, client, UInt16(noticePort))
            return 0
        }
    }

    // MARK: - Scan channel

    private func serveScan(_ connection: Int32, _ client: sockaddr_in) {
        let number = state.withLock { state in
            state.connections += 1
            return state.connections
        }
        while let request = Self.receiveFrame(connection), request.count >= 64,
            let wanted = request.read(at: 36), let sending = request.read(at: 40) {
            let mac = Data(request[16..<22])
            let cdb = [UInt8](request[48..<64])
            let dataOut = Data(request.dropFirst(64).prefix(Int(sending)))
            let isHolder = state.withLock { $0.holder?.mac == mac }
            // Only the iX1300 says anything to a stranger, and little.
            let isPublic = state.withLock { $0.behavior.model == .iX1300 }
                && (cdb[0] == 0xC2 || cdb[0] == 0x12)
            guard isHolder || isPublic else { return }

            let (status, data) = answer(cdb, dataOut, wanted: Int(wanted), on: number)
            var reply = Data(count: 40)
            reply.write(UInt32(40 + data.count), at: 0)
            reply.replaceSubrange(4..<8, with: Data("VENS".utf8))
            reply.write(status, at: 12)
            reply.append(data)
            guard Self.sendAll(reply, on: connection) else { return }
        }
    }

    private func answer(
        _ cdb: [UInt8], _ dataOut: Data, wanted: Int, on connection: Int
    ) -> (UInt32, Data) {
        state.withLock { state in
            state.log.opcodes.append(cdb[0])
            func refuse(_ sense: [UInt8]) -> (UInt32, Data) {
                state.sense = sense
                return (2, Data())
            }
            let noPaper: [UInt8] = [3, 0x80, 0x03]
            let illegal: [UInt8] = [5, 0x20, 0x00]

            switch cdb[0] {
            case 0x03:
                var sense = Data(count: 18)
                sense[0] = 0xF0
                if let key = state.sense.first {
                    sense[2] = key
                    if state.sense.count > 2 {
                        sense[12] = state.sense[1]
                        sense[13] = state.sense[2]
                    }
                }
                state.sense = []
                return (0, sense)
            case 0xC2:
                var status = Data(count: wanted)
                if state.fedSheets >= state.behavior.sheets.count { status[3] = 0x80 }
                if wanted >= 0x30 {
                    status.replaceSubrange(
                        0x20..<0x28, with: state.behavior.hostID ?? Data(repeating: 0xFF, count: 8))
                }
                return (0, status)
            case 0xD5:
                state.jobConnection = connection
                state.fedSheets = 0
                return (0, Data(count: 8))
            case 0xD8:
                return (0, Data())
            case 0xE9:
                state.log.window = dataOut
                return (0, Data())
            case 0xD4:
                state.log.parameters = dataOut
                return (0, Data())
            case 0xE0:
                guard state.jobConnection != nil else { return refuse(illegal) }
                if state.behavior.jamAtSheet == state.fedSheets { return refuse([3, 0x80, 0x01]) }
                guard state.fedSheets < state.behavior.sheets.count else { return refuse(noPaper) }
                state.fedSheets += 1
                state.waits = state.behavior.waitsPerSide
                state.sent = [:]
                return (0, Data())
            case 0xD6:
                state.log.endedOnJobConnection = state.jobConnection == connection
                // The iX500 leaves this unanswered on the job's connection.
                if state.behavior.model == .iX500, state.jobConnection == connection {
                    return refuse(illegal)
                }
                state.jobConnection = nil
                state.log.jobs += 1
                state.behavior.sheets.removeFirst(state.fedSheets)
                state.fedSheets = 0
                return (0, Data())
            case 0xDC:
                guard state.isRegistering, cdb[2] == 0, dataOut.count == 16 else {
                    return refuse(illegal)
                }
                state.behavior.hostID = Data(dataOut.prefix(8))
                return (0, Data([0x80, 0]))
            case 0x28:
                return read(cdb, &state)
            default:
                return refuse(illegal)
            }
        }
    }

    private func read(_ cdb: [UInt8], _ state: inout State) -> (UInt32, Data) {
        let sheet = state.fedSheets - 1
        let sides = state.behavior.sheets[sheet]
        let isBack = cdb[5] == 0x80
        let side = sides[isBack ? 1 : 0]
        guard Int(cdb[10]) == (2 * sheet + (isBack ? 1 : 0)) & 0xFF else {
            state.sense = [5, 0x24, 0]
            return (2, Data())
        }
        if cdb[2] == 0x80 {
            var size = Data(count: 32)
            let (width, height) = Self.size(of: side) ?? (100, 100)
            size.write(UInt32(width), at: 0)
            size.write(UInt32(height), at: 4)
            size.write(UInt32(width), at: 8)
            size.write(UInt32(state.behavior.sheetLines ?? height), at: 12)
            // With the read prefix in front, as the iX1300 does now and then.
            return (0, state.behavior.model == .iX1300 ? Data([cdb[10], 0]) + size : size)
        }
        if state.waits > 0 {
            state.waits -= 1
            state.sense = [3, 0x80, 0x13]
            return (2, Data([0xEE, 0xEE, 0xEE, 0xEE]))
        }
        let key = isBack ? 1 : 0
        let start = state.sent[key, default: 0]
        let part = side.dropFirst(start).prefix(state.behavior.longestPart)
        state.sent[key] = start + part.count
        let reply = Data([cdb[10], cdb[11]]) + part
        guard start + part.count >= side.count else { return (0, reply) }
        state.waits = state.behavior.waitsPerSide
        state.sense = [0x60]
        return (2, reply)
    }

    // MARK: - Pages

    private static func size(of jpeg: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return (image.width, image.height)
    }

    // MARK: - Sockets

    private static func run(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread { body() }
        thread.stackSize = 1 << 20
        thread.start()
    }

    private static func listen(
        _ type: Int32, port: UInt16
    ) throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, type, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(descriptor, pointer, length) == 0
                    && (type == SOCK_DGRAM || Darwin.listen(descriptor, 8) == 0)
                    && getsockname(descriptor, pointer, &length) == 0
            }
        }
        guard isListening else {
            let code = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    private func accept(_ listener: Int32, serve: (Int32, sockaddr_in) -> Void) {
        while !isStopped.load(ordering: .relaxed) {
            var client = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let connection = withUnsafeMutablePointer(to: &client) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listener, $0, &length)
                }
            }
            guard connection >= 0 else { return }
            var on: Int32 = 1
            setsockopt(
                connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var greeting = Data(count: 16)
            greeting.write(16, at: 0)
            greeting.replaceSubrange(4..<8, with: Data("VENS".utf8))
            if Self.sendAll(greeting, on: connection) { serve(connection, client) }
            close(connection)
        }
    }

    private static func receiveFrame(_ descriptor: Int32) -> Data? {
        func read(_ count: Int) -> Data? {
            var data = Data(count: count)
            var filled = 0
            while filled < count {
                let got = data.withUnsafeMutableBytes {
                    recv(descriptor, $0.baseAddress! + filled, count - filled, 0)
                }
                guard got > 0 else { return nil }
                filled += got
            }
            return data
        }
        guard let head = read(8), let length = head.read(at: 0), (32...65536).contains(length)
        else { return nil }
        if length == 8 { return head }
        return read(Int(length) - 8).map { head + $0 }
    }

    @discardableResult
    private static func sendAll(_ data: Data, on descriptor: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    private static func send(_ data: Data, on descriptor: Int32, to client: sockaddr_in) {
        var client = client
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &client) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(
                        descriptor, bytes.baseAddress, bytes.count, 0, $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

nonisolated private extension Data {
    func read(at offset: Int) -> UInt32? {
        guard count >= offset + 4 else { return nil }
        return self[(startIndex + offset)..<(startIndex + offset + 4)]
            .reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func write(_ value: UInt32, at offset: Int) {
        for index in 0..<4 {
            self[startIndex + offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index))
        }
    }
}
