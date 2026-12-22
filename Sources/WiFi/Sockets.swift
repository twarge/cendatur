import Darwin
import Foundation

// Plain sockets rather than Network.framework: discovery needs to broadcast,
// which Network.framework can't, and the driver is written to block, as the
// USB one does. Callers run these off the main thread.

nonisolated struct SocketError: Error, LocalizedError {
    let code: Int32
    var errorDescription: String? {
        switch code {
        case ETIMEDOUT: "The scanner stopped answering"
        case ECONNREFUSED: "The scanner refused the connection"
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN: "The scanner can't be reached on this network"
        case ECONNRESET, EPIPE, ENOTCONN: "The scanner closed the connection"
        default: "Network error: \(String(cString: strerror(code)))"
        }
    }
}

nonisolated private extension Duration {
    /// For poll(2), rounded up so a short wait isn't none at all.
    var pollMilliseconds: Int32 {
        let (seconds, attoseconds) = components
        let milliseconds = seconds * 1000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: max(0, milliseconds))
    }
}

/// Waits until the socket is ready; false when time runs out first.
nonisolated private func wait(
    on descriptor: Int32, for events: Int32, until deadline: ContinuousClock.Instant
) throws -> Bool {
    while true {
        var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        let ready = poll(&entry, 1, (deadline - .now).pollMilliseconds)
        if ready > 0 { return true }
        if ready == 0 { return false }
        guard errno == EINTR else { throw SocketError(code: errno) }
    }
}

nonisolated private func withSocketAddress<Result>(
    _ address: IPv4Address, _ port: UInt16,
    _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
) -> Result {
    var storage = sockaddr_in()
    storage.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    storage.sin_family = sa_family_t(AF_INET)
    storage.sin_port = port.bigEndian
    storage.sin_addr.s_addr = address.value.bigEndian
    return withUnsafePointer(to: storage) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
}

/// The address and port this end of a socket is bound to.
nonisolated private func localName(of descriptor: Int32) -> (address: IPv4Address, port: UInt16)? {
    var storage = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &storage) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(descriptor, $0, &length)
        }
    }
    guard result == 0 else { return nil }
    return (
        IPv4Address(value: UInt32(bigEndian: storage.sin_addr.s_addr)),
        UInt16(bigEndian: storage.sin_port))
}

nonisolated private func makeSocket(_ type: Int32) throws -> Int32 {
    let descriptor = socket(AF_INET, type, 0)
    guard descriptor >= 0 else { throw SocketError(code: errno) }
    _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    var on: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    return descriptor
}

/// One TCP connection to the scanner, carrying the frames of §8.3.
nonisolated final class FrameConnection {
    private let descriptor: Int32
    private var isClosed = false

    /// Connects and takes the scanner's greeting.
    init(to address: IPv4Address, port: UInt16, timeout: Duration) throws {
        descriptor = try makeSocket(SOCK_STREAM)
        do {
            var on: Int32 = 1
            setsockopt(
                descriptor, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            let deadline = ContinuousClock.now + timeout
            let result = withSocketAddress(address, port) { connect(descriptor, $0, $1) }
            if result != 0 {
                guard errno == EINPROGRESS else { throw SocketError(code: errno) }
                guard try wait(on: descriptor, for: POLLOUT, until: deadline) else {
                    throw SocketError(code: ETIMEDOUT)
                }
                var failure: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length)
                guard failure == 0 else { throw SocketError(code: failure) }
            }
            _ = try receive(until: deadline)
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    /// The scanner serves one connection at a time, so the next one may have
    /// to wait for this.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        Darwin.close(descriptor)
    }

    /// Sends a frame and waits for the scanner's answer.
    func exchange(_ frame: Data, timeout: Duration) throws -> Data {
        guard !isClosed else { throw SocketError(code: ENOTCONN) }
        let deadline = ContinuousClock.now + timeout
        var sent = 0
        try frame.withUnsafeBytes { bytes in
            while sent < bytes.count {
                let count = Darwin.send(
                    descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count > 0 {
                    sent += count
                } else if errno == EAGAIN {
                    guard try wait(on: descriptor, for: POLLOUT, until: deadline) else {
                        throw SocketError(code: ETIMEDOUT)
                    }
                } else if errno != EINTR {
                    throw SocketError(code: errno)
                }
            }
        }
        return try receive(until: deadline)
    }

    private func receive(until deadline: ContinuousClock.Instant) throws -> Data {
        var frame = Data(count: 8)
        try fill(&frame, from: 0, until: deadline)
        let length = try VENS.frameLength(frame)
        frame.append(Data(count: length - 8))
        try fill(&frame, from: 8, until: deadline)
        return frame
    }

    private func fill(
        _ data: inout Data, from start: Int, until deadline: ContinuousClock.Instant
    ) throws {
        try data.withUnsafeMutableBytes { bytes in
            var filled = start
            while filled < bytes.count {
                let count = recv(
                    descriptor, bytes.baseAddress! + filled, bytes.count - filled, 0)
                if count > 0 {
                    filled += count
                } else if count == 0 {
                    throw SocketError(code: ECONNRESET)
                } else if errno == EAGAIN {
                    guard try wait(on: descriptor, for: POLLIN, until: deadline) else {
                        throw SocketError(code: ETIMEDOUT)
                    }
                } else if errno != EINTR {
                    throw SocketError(code: errno)
                }
            }
        }
    }
}

/// A UDP socket: probes and keep-alives out, replies and notices in.
nonisolated final class DatagramSocket: Sendable {
    private let descriptor: Int32
    let port: UInt16

    /// Bound to a port the system picks, on every interface.
    init() throws {
        let descriptor = try makeSocket(SOCK_DGRAM)
        var on: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        let bound = withSocketAddress(IPv4Address(value: 0), 0) { bind(descriptor, $0, $1) }
        guard bound == 0, let name = localName(of: descriptor) else {
            let code = errno
            close(descriptor)
            throw SocketError(code: code)
        }
        self.descriptor = descriptor
        port = name.port
    }

    deinit { close(descriptor) }

    /// Returns 0, or why it wasn't sent. A probe that goes astray is normal,
    /// so this doesn't throw.
    @discardableResult
    func send(_ data: Data, to address: IPv4Address, port: UInt16) -> Int32 {
        let count = data.withUnsafeBytes { bytes in
            withSocketAddress(address, port) {
                sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, $1)
            }
        }
        return count < 0 ? errno : 0
    }

    /// The next datagram, or nil when none comes in time.
    func receive(within time: Duration) -> (data: Data, sender: IPv4Address)? {
        let deadline = ContinuousClock.now + time
        while (try? wait(on: descriptor, for: POLLIN, until: deadline)) == true {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var storage = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                }
            }
            if count >= 0 {
                return (
                    Data(buffer.prefix(count)),
                    IPv4Address(value: UInt32(bigEndian: storage.sin_addr.s_addr)))
            }
            // An unreachable probe comes back as an error here; the socket is
            // still good for the next one.
            if errno == EBADF || ContinuousClock.now >= deadline { return nil }
        }
        return nil
    }

    /// The address this device would use to reach `address`. Sends nothing.
    static func localAddress(toReach address: IPv4Address) -> IPv4Address? {
        guard let probe = try? makeSocket(SOCK_DGRAM) else { return nil }
        defer { close(probe) }
        guard withSocketAddress(address, VENS.discoveryPort, { connect(probe, $0, $1) }) == 0
        else { return nil }
        return localName(of: probe)?.address
    }
}

/// An IPv4 network this device is on.
nonisolated struct LocalNetwork: Equatable {
    let address: IPv4Address
    let mask: UInt32

    var broadcast: IPv4Address { IPv4Address(value: address.value | ~mask) }

    /// Every other address on the network, or none when there are more than
    /// a /22 holds: too many to ask one by one.
    var neighbours: [IPv4Address] {
        let hosts = ~mask
        guard hosts >= 2, hosts <= 1023 else { return [] }
        let base = address.value & mask
        return (1..<hosts).map { IPv4Address(value: base | $0) }.filter { $0 != address }
    }

    /// The networks a scanner could be on: up, broadcast-capable (which
    /// leaves out cellular and VPNs), and with a real address.
    static func current() -> [LocalNetwork] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }

        func value(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
        }
        return sequence(first: list, next: \.pointee.ifa_next).compactMap { entry in
            let flags = Int32(entry.pointee.ifa_flags)
            let needed = IFF_UP | IFF_RUNNING | IFF_BROADCAST
            guard flags & needed == needed, flags & IFF_LOOPBACK == 0,
                let address = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask,
                address.pointee.sa_family == sa_family_t(AF_INET)
            else { return nil }
            let own = value(address)
            // 169.254.x.x: an interface that never got an address.
            guard own >> 16 != 0xA9FE else { return nil }
            return LocalNetwork(address: IPv4Address(value: own), mask: value(mask))
        }
    }
}
