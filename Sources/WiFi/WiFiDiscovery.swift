import Foundation

/// Finds scanners on the local network (docs/PROTOCOL.md §8.2).
///
/// A broadcast asks every scanner at once, but iOS only lets an app with
/// Apple's multicast entitlement send one. Where broadcasting is refused or
/// brings nothing, each address on the network is asked on its own instead,
/// which needs only the user's permission to use the local network.
nonisolated enum WiFiDiscovery {
    /// Looks for up to `timeout`, or until `isWanted` recognizes a scanner.
    ///
    /// - Parameter known: addresses to ask directly, first.
    /// - Parameter searching: whether to look beyond those.
    static func scanners(
        known: [IPv4Address] = [], searching: Bool = true, timeout: Duration = .seconds(6),
        port: UInt16 = VENS.discoveryPort,
        until isWanted: @escaping @Sendable (WiFiScannerInfo) -> Bool = { _ in false }
    ) async -> [WiFiScannerInfo] {
        let cancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        returning: search(
                            known: known, searching: searching, timeout: timeout, port: port,
                            until: isWanted, cancelled: cancelled))
                }
            }
        } onCancel: {
            cancelled.cancel()
        }
    }

    private static func search(
        known: [IPv4Address], searching: Bool, timeout: Duration, port: UInt16,
        until isWanted: (WiFiScannerInfo) -> Bool, cancelled: CancelFlag
    ) -> [WiFiScannerInfo] {
        guard let socket = try? DatagramSocket() else { return [] }
        var found: [WiFiScannerInfo] = []
        let deadline = ContinuousClock.now + timeout
        var round = 0
        var sweepsLeft = 2  // a whole network twice: enough to wake a sleeping scanner

        func ask(_ address: IPv4Address, from host: IPv4Address) -> Int32 {
            socket.send(
                VENS.probe(.discover, from: host, replyPort: socket.port), to: address, port: port)
        }

        while ContinuousClock.now < deadline, !cancelled.isCancelled {
            for address in known {
                if let host = DatagramSocket.localAddress(toReach: address) {
                    _ = ask(address, from: host)
                }
            }
            if !searching, !known.isEmpty {
                // A dozing scanner misses this device's question of who has its
                // address, so nothing sent there arrives. It does wake to a
                // broadcast; replies from any other scanner are ignored below.
                for network in LocalNetwork.current() {
                    _ = ask(network.broadcast, from: network.address)
                }
            }
            if searching {
                // Taken afresh each round: the network may only just have
                // come up, or permission only just been given.
                var swept = false
                for network in LocalNetwork.current() {
                    let refused = ask(network.broadcast, from: network.address) != 0
                    guard refused || (round >= 2 && found.isEmpty), sweepsLeft > 0 else { continue }
                    swept = true
                    for (index, neighbour) in network.neighbours.enumerated() {
                        _ = ask(neighbour, from: network.address)
                        // Let the send queue empty rather than overflow it.
                        if index % 64 == 63 { usleep(10_000) }
                    }
                }
                if swept { sweepsLeft -= 1 }
            }
            round += 1

            let nextRound = min(deadline, .now + .seconds(1))
            while ContinuousClock.now < nextRound, !cancelled.isCancelled {
                let slice = min(.milliseconds(200), nextRound - .now)
                guard let (data, sender) = socket.receive(within: slice) else { continue }
                guard searching || known.contains(sender),
                    !found.contains(where: { $0.address == sender }),
                    let host = DatagramSocket.localAddress(toReach: sender),
                    let scanner = WiFiScannerInfo(
                        data, from: sender, localAddress: host, discoveryPort: port)
                else { continue }
                found.append(scanner)
                if isWanted(scanner) { return [scanner] }
            }
        }
        return found
    }
}
