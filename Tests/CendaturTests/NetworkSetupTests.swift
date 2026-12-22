import Foundation
import Testing

@testable import Cendatur

/// A scanner's network setup in miniature (docs/PROTOCOL.md §8.11).
///
/// Unchecked because each test uses it from one thread.
nonisolated private final class SetupLink: ScannerLink, @unchecked Sendable {
    var startAnswer: UInt8 = 0
    var password = "173206219"
    /// The network it's on, as its settings file has it.
    var settings = "[system]\nWifiMode=0\n[wlan]\nEssid=Old\nApAuth=WPA2\nApCiphers=AES\nSecKey=111222\n[ap]\nEssid=iX500\nSecKey=999\n"
    var busyAnswers = 2
    /// Reads of the state before the network has given it an address.
    var addressDelay = 2
    private(set) var operations: [UInt32] = []
    private(set) var joins: [Data] = []
    private(set) var isInSession = false
    private(set) var sessions = 0
    private var pending = Data()
    private var busyLeft = 0

    func send(cdb: [UInt8], dataOut: Data?, dataIn: Int) throws -> (
        status: CommandStatus, data: Data
    ) {
        switch cdb[0] {
        case 0x1D:
            let sent = [UInt8](dataOut ?? Data())
            #expect(Int(cdb[3]) << 8 | Int(cdb[4]) == sent.count)
            receive(sent)
            return (.good, Data())
        case 0x1C:
            #expect(Int(cdb[3]) << 8 | Int(cdb[4]) == dataIn)
            if busyLeft > 0 {
                busyLeft -= 1
                return (.good, Data([1]) + Data(count: dataIn - 1))
            }
            return (.good, (pending + Data(count: dataIn)).prefix(dataIn))
        default:
            return (.good, Data(count: dataIn))
        }
    }

    private func receive(_ sent: [UInt8]) {
        let name = String(decoding: sent.prefix(16), as: UTF8.self)
        switch name {
        case "SETUP NET START ":
            pending = Data([startAnswer])
            isInSession = startAnswer == 0
            sessions += 1
        case "SETUP NET END   ":
            pending = Data([0])
            isInSession = false
        case "SETUP NET CMD   ":
            #expect(isInSession)
            #expect(Int(sent[16]) << 8 | Int(sent[17]) == sent.count - 36 + 16)
            let operation = UInt32(sent[20]) | UInt32(sent[21]) << 8
            operations.append(operation)
            busyLeft = busyAnswers
            let (result, data) = answer(operation, Data(sent[36...]))
            var reply = Data(count: 20)
            reply[4] = sent[20]
            reply[5] = sent[21]
            reply[9] = UInt8(result >> 8)
            reply[16] = UInt8(data.count & 0xFF)
            reply[17] = UInt8(data.count >> 8)
            pending = reply + data
        default:
            Issue.record("unexpected command \(name)")
        }
    }

    private func answer(_ operation: UInt32, _ payload: Data) -> (UInt32, Data) {
        switch operation {
        case 0x01: return (0, Data([UInt8(settings.utf8.count), 0, 0, 0]))
        case 0x02: return (0, Data(settings.utf8))
        case 0x07:
            addressDelay -= 1
            var state = Data(count: 560)
            state.replaceSubrange(0..<5, with: Data("iX500".utf8))
            let address = Data((addressDelay < 0 ? "10.0.0.9" : "0.0.0.0").utf8)
            state.replaceSubrange(424..<424 + address.count, with: address)
            return (0, state)
        case 0x1006:
            joins.append(payload)
            let key = String(decoding: payload[52..<244].prefix { $0 != 0 }, as: UTF8.self)
            return ([password, "111222"].contains(key) ? 0 : 0x1000, Data())
        default: return (0, Data())
        }
    }
}

struct NetworkSetupTests {
    private func session(
        _ link: SetupLink, _ model: NetworkSetup.Model = .iX500
    ) -> NetworkSetup.Session<SetupLink> {
        NetworkSetup.Session(link: link, model: model, interval: 0)
    }

    private func credentials(_ password: String) -> NetworkSetup.Credentials {
        .init(network: .init(name: "New"), encodedPassword: Data(password.utf8))
    }

    /// The iX1300's published example, and the first characters of the iX500's key.
    @Test func passwordsAreEncodedForTheModel() {
        #expect(NetworkSetup.Model.iX1300.encoded(password: "1234") == Data("172131179178".utf8))
        // a=97, Q=81: 49+11+97, 50+11+81
        #expect(NetworkSetup.Model.iX500.encoded(password: "12") == Data("157142".utf8))
        #expect(
            NetworkSetup.Model.iX500.encoded(password: String(repeating: "~", count: 64)).count
                == 192)
    }

    @Test func aJoinIsLaidOutAsSpecified() throws {
        let payload = try NetworkSetup.joinPayload(credentials("157142"))
        #expect(payload.count == 248)
        #expect(payload.prefix(4) == Data("New\0".utf8))
        #expect(payload[36..<41] == Data("WPA2\0".utf8))
        #expect(payload[44..<48] == Data("AES\0".utf8))
        #expect(payload[52..<59] == Data("157142\0".utf8))
        let command = NetworkSetup.command(0x1006, payload: payload, dataLength: 248)
        #expect(command.count == 284)
        #expect(command[16..<24] == Data([0x01, 0x08, 0, 0, 0x06, 0x10, 0, 0]))
        #expect(command[32..<36] == Data([0xF8, 0, 0, 0]))
    }

    @Test(arguments: ["", String(repeating: "n", count: 33)])
    func aNameTheScannerCannotHoldIsRefused(name: String) {
        #expect(throws: NetworkSetup.SetupError.invalidName) {
            try NetworkSetup.joinPayload(
                .init(network: .init(name: name), encodedPassword: Data()))
        }
    }

    @Test(arguments: [
        ("1234567", false), ("12345678", true), ("pass word", true), ("pässword1", false),
        (String(repeating: "a", count: 63), true), (String(repeating: "a", count: 64), true),
        (String(repeating: "z", count: 64), false),
    ])
    func impossiblePasswordsAreCaughtFirst(password: String, isPossible: Bool) {
        let problem = NetworkSetup.problem(withPassword: password, for: .init(name: "n"))
        #expect((problem == nil) == isPossible)
    }

    @Test func networksAreListedOnceStrongestFirst() {
        func entry(_ name: String, _ authentication: String, _ signal: Int32) -> Data {
            var entry = Data(count: 60)
            entry.replaceSubrange(0..<name.utf8.count, with: Data(name.utf8))
            entry.replaceSubrange(
                36..<36 + authentication.utf8.count, with: Data(authentication.utf8))
            withUnsafeBytes(of: signal.littleEndian) { entry.replaceSubrange(52..<56, with: $0) }
            return entry
        }
        let data =
            Data([4, 0, 0, 0, 4, 0, 0, 0]) + entry("Far", "WPA2", -80) + entry("Near", "OPEN", -40)
            + entry("Far", "WPA2", -60) + entry("", "WPA2", -30)
        let networks = NetworkSetup.networks(in: data)
        #expect(networks.map(\.name) == ["Near", "Far"])
        #expect(networks.map(\.signal) == [-40, -60])
        #expect(networks[0].isOpen)
        // A count that promises more than was sent.
        #expect(NetworkSetup.networks(in: Data([9, 0, 0, 0, 9, 0, 0, 0])).isEmpty)
    }

    @Test func joiningWaitsForAnAddress() throws {
        let link = SetupLink()
        let session = session(link)
        let state = try session.run { try session.join(credentials(link.password)) }
        #expect(state.address?.description == "10.0.0.9")
        #expect(link.operations == [0x01, 0x02, 0x1006, 0x07, 0x07, 0x07])
        #expect(!link.isInSession)
    }

    @Test func aWrongPasswordPutsTheOldNetworkBack() throws {
        let link = SetupLink()
        let session = session(link)
        #expect(throws: NetworkSetup.SetupError.wrongPassword(restored: true)) {
            try session.run { try session.join(credentials("000")) }
        }
        #expect(link.joins.count == 2)
        #expect(link.joins.last?.prefix(4) == Data("Old\0".utf8))
        #expect(link.joins.last?[52..<59] == Data("111222\0".utf8))
        #expect(!link.isInSession)
    }

    @Test func withNoOldNetworkThereIsNothingToPutBack() throws {
        let link = SetupLink()
        link.settings = "[wlan]\nEssid=\nApAuth=\nApCiphers=\nSecKey=\n"
        let session = session(link)
        #expect(throws: NetworkSetup.SetupError.wrongPassword(restored: nil)) {
            try session.run { try session.join(credentials("000")) }
        }
        #expect(link.joins.count == 1)
    }

    @Test func theIX1300IsToldToStayAClient() throws {
        let link = SetupLink()
        let session = session(link, .iX1300)
        _ = try session.run { try session.join(credentials(link.password)) }
        #expect(link.operations.contains(0x1106))
    }

    @Test func aScannerWithItsWiFiOffSaysSo() {
        let link = SetupLink()
        link.startAnswer = 0x81
        #expect(throws: NetworkSetup.SetupError.wifiSwitchedOff) {
            try session(link).run {}
        }
        #expect(link.operations.isEmpty)
    }
}
