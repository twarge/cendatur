import Foundation
import Synchronization

/// Keeps every exchange with the scanner during a diagnostics run, for the
/// report's transcript: the command, its status packet, and the leading bytes
/// of each data phase. Image data is cut to a few bytes — enough to tell raw
/// pixels from a compressed stream, never enough to show what was on a page.
///
/// What it records are first-hand observations of the customer's scanner,
/// the same standing as the captures docs/PROTOCOL.md was written from.
nonisolated final class TransferRecorder: Sendable {
    struct Exchange: Sendable {
        let cdb: [UInt8]
        let dataOutCount: Int
        /// The leading bytes of what was sent.
        let dataOut: [UInt8]
        let requested: Int
        let receivedCount: Int
        /// The leading bytes of what came back.
        let received: [UInt8]
        let statusPacket: [UInt8]
        let error: String?
        /// Consecutive identical exchanges collapse into one, counted here —
        /// a sensor polled while waiting for a button press, say.
        var repeats = 1
        var elapsed: Duration

        func isRepeat(of other: Exchange) -> Bool {
            cdb == other.cdb && dataOut == other.dataOut && dataOutCount == other.dataOutCount
                && requested == other.requested && receivedCount == other.receivedCount
                && received == other.received && statusPacket == other.statusPacket
                && error == other.error
        }

        var isImageRead: Bool {
            cdb.count > 2 && cdb[0] == ScannerCommands.Opcode.read.rawValue
                && cdb[2] == ScannerCommands.ReadType.image.rawValue
        }

        /// Status byte 9 (docs/PROTOCOL.md §2), in words.
        var statusSummary: String {
            if let error { return "failed: \(error)" }
            guard statusPacket.count > 9 else { return "no status" }
            switch statusPacket[9] {
            case 0x00: return "good"
            case 0x02: return "check condition"
            case let other: return String(format: "status 0x%02x", other)
            }
        }
    }

    struct Step: Sendable {
        let name: String
        var exchanges: [Exchange] = []
        /// Past `detailLimit`, exchanges are only counted, by kind.
        var tally: [String: Int] = [:]
    }

    static let detailLimit = 300
    static let keptBytes = 256
    static let keptImageBytes = 16

    private let steps = Mutex<[Step]>([])

    /// Starts a new section of the transcript.
    func begin(step name: String) {
        steps.withLock { $0.append(Step(name: name)) }
    }

    func record(
        cdb: [UInt8], dataOut: Data?, requested: Int, received: Data, statusPacket: Data,
        error: Error?, elapsed: Duration
    ) {
        let isImageRead =
            cdb.count > 2 && cdb[0] == ScannerCommands.Opcode.read.rawValue
            && cdb[2] == ScannerCommands.ReadType.image.rawValue
        let exchange = Exchange(
            cdb: cdb,
            dataOutCount: dataOut?.count ?? 0,
            dataOut: Array((dataOut ?? Data()).prefix(Self.keptBytes)),
            requested: requested,
            receivedCount: received.count,
            received: Array(received.prefix(isImageRead ? Self.keptImageBytes : Self.keptBytes)),
            statusPacket: Array(statusPacket),
            error: error?.localizedDescription,
            elapsed: elapsed)

        steps.withLock { steps in
            if steps.isEmpty { steps.append(Step(name: "start")) }
            let step = steps.count - 1
            if steps[step].tally.isEmpty, let last = steps[step].exchanges.indices.last,
                exchange.isRepeat(of: steps[step].exchanges[last]) {
                steps[step].exchanges[last].repeats += 1
                steps[step].exchanges[last].elapsed += elapsed
            } else if steps[step].exchanges.count < Self.detailLimit {
                steps[step].exchanges.append(exchange)
            } else {
                steps[step].tally[Self.kind(of: exchange), default: 0] += 1
            }
        }
    }

    var transcript: [Step] {
        steps.withLock { $0 }
    }

    /// One line standing for every exchange of its kind past the limit.
    private static func kind(of exchange: Exchange) -> String {
        "\(ScannerCommands.name(of: exchange.cdb)) \(hex(exchange.cdb))"
            + " → \(exchange.statusSummary), \(exchange.receivedCount) bytes in"
    }
}

nonisolated func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}
