import CoreGraphics
import Foundation
import Synchronization

// What the two drivers, USB and Wi-Fi, have in common: one command and its
// answer, and what a batch of scanned sheets reports as it goes.

/// What reading a sheet asks of the connection: one command, its data, its
/// status. `USBTransport` and `VENSLink` are the real ones; tests stand a
/// simulated scanner in their place.
nonisolated protocol ScannerLink {
    func send(cdb: [UInt8], dataOut: Data?, dataIn: Int) throws -> (
        status: CommandStatus, data: Data
    )
}

/// The scanner's reply to a command, a SCSI status byte.
nonisolated enum CommandStatus: Equatable {
    /// 0x00 — the command completed.
    case good
    /// 0x02 — check condition; issue REQUEST SENSE.
    case checkCondition
    case other(UInt8)

    init(byte: UInt8) {
        switch byte {
        case 0x00: self = .good
        case 0x02: self = .checkCondition
        default: self = .other(byte)
        }
    }
}

nonisolated enum BatchEvent: Sendable {
    case pageStarted(index: Int)
    case pagePartial(index: Int, image: CGImage, fraction: Double?)
    case pageComplete(index: Int, image: CGImage)
}

nonisolated struct BatchResult: Sendable {
    let pagesScanned: Int
    let feederWasEmpty: Bool
    /// Setup steps the scanner refused and a lenient batch went on
    /// without; always empty otherwise.
    var skippedSetupSteps: [String] = []
}

nonisolated enum ScanError: Error, LocalizedError {
    case notOpen
    case notAScanner
    case unexpectedStatus(String)
    case scannerError(key: UInt8, asc: UInt8, ascq: UInt8)
    /// The scanner rejected a command of the setup sequence as one it
    /// doesn't accept — the sign of a model that differs from the one the
    /// sequence was captured from.
    case setupRefused(step: String, key: UInt8, asc: UInt8, ascq: UInt8)

    var errorDescription: String? {
        switch self {
        case .notOpen: "No scanner connection"
        case .notAScanner:
            "That USB device isn't a scanner this app can drive"
        case .unexpectedStatus(let detail): detail
        case .scannerError(let key, let asc, let ascq):
            Self.describe(key: key, asc: asc, ascq: ascq)
        case .setupRefused(let step, let key, let asc, let ascq):
            String(
                format: "The scanner didn't accept the setup step “%@” "
                    + "(sense %02x/%02x/%02x). Help ▸ Scanner Diagnostics "
                    + "can make a report of how it responds.",
                step, key, asc, ascq)
        }
    }

    /// SCSI-2 sense keys, plus the vendor conditions we have observed.
    private static func describe(key: UInt8, asc: UInt8, ascq: UInt8) -> String {
        switch (key, asc, ascq) {
        case (0x02, _, _): "The scanner is not ready"
        case (0x03, 0x80, 0x01): "Paper jam — clear the feeder and try again"
        case (0x03, 0x80, 0x02): "The scanner cover is open"
        case (0x03, 0x80, 0x03), (0x03, 0x80, 0x04): "The feeder is empty"
        case (0x03, 0x80, 0x07): "Two sheets went in at once — reload the feeder and try again"
        case (0x06, _, _): "The scanner was reset"
        default:
            String(
                format: "Scanner error (sense %02x/%02x/%02x)", key, asc, ascq)
        }
    }
}

/// Set from outside the actor so a running scan can be interrupted.
nonisolated final class CancelFlag: Sendable {
    private let cancelled = Atomic<Bool>(false)

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    func reset() {
        cancelled.store(false, ordering: .relaxed)
    }

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }
}
