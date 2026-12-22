import Foundation
import Testing

@testable import Cendatur

private final class FakeStore: SettingsStore {
    var entries: [String: Data] = [:]
    private(set) var writes = 0

    func data(forKey key: String) -> Data? { entries[key] }
    func set(_ data: Data?, forKey key: String) {
        entries[key] = data
        writes += 1
    }
}

@MainActor
struct SettingsSyncTests {
    private let store = FakeStore()
    private var sync: SettingsSync { SettingsSync(store: store) }

    private func scanner(_ name: String = "iX500-TEST0700") throws -> SavedWiFiScanner {
        let json = """
            {"mac":"AFNJTQAB","name":"\(name)","modelName":"ScanSnap iX500","address":{"value":167772169}}
            """
        return try JSONDecoder().decode(SavedWiFiScanner.self, from: Data(json.utf8))
    }

    @Test func aNewDeviceTakesOnTheOthersSettings() throws {
        var mac = ScanSettings()
        mac.resolution = 600
        mac.mode = .gray
        mac.skipBlankPages = false
        mac.wifiScanner = try scanner()
        _ = sync.reconciled(mac)

        let phone = sync.reconciled(ScanSettings())
        #expect(phone.resolution == 600)
        #expect(phone.mode == .gray)
        #expect(!phone.skipBlankPages)
        #expect(phone.wifiScanner == mac.wifiScanner)
    }

    /// Its untouched defaults must not undo what others have chosen.
    @Test func aNewDeviceWritesNothing() {
        _ = sync.reconciled(ScanSettings())
        #expect(store.writes == 0)
    }

    @Test func whatBelongsToADeviceStaysThere() {
        var mac = ScanSettings()
        mac.wifiButton = true
        mac.hardwareButton = false
        mac.destinationPath = "~/Elsewhere"
        mac.destinationBookmark = Data([1])
        mac.menuBarOnly = true
        mac.launchAtLogin = true
        mac.promptedForFolder = true
        mac.prefersICloud = false
        _ = sync.reconciled(mac)
        sync.push(from: ScanSettings(), to: mac)
        #expect(store.entries.isEmpty)
    }

    @Test func takingOnSettingsKeepsTheDevicesOwn() {
        var other = ScanSettings()
        other.resolution = 150
        sync.push(from: ScanSettings(), to: other)

        var mine = ScanSettings()
        mine.wifiButton = true
        mine.destinationPath = "~/Mine"
        let result = sync.reconciled(mine)
        #expect(result.resolution == 150)
        #expect(result.wifiButton)
        #expect(result.destinationPath == "~/Mine")
    }

    @Test func changesToDifferentSettingsBothLast() {
        let start = ScanSettings()
        var phone = start
        phone.resolution = 600
        var mac = start
        mac.deskew = false
        sync.push(from: start, to: phone)
        sync.push(from: start, to: mac)
        for device in [sync.reconciled(phone), sync.reconciled(mac)] {
            #expect(device.resolution == 600)
            #expect(!device.deskew)
        }
    }

    /// Going back to the default is a choice like any other.
    @Test func aSettingPutBackToItsDefaultIsPassedOn() {
        var changed = ScanSettings()
        changed.resolution = 600
        sync.push(from: ScanSettings(), to: changed)
        sync.push(from: changed, to: ScanSettings())
        #expect(sync.reconciled(changed).resolution == ScanSettings().resolution)
    }

    @Test func forgettingTheScannerForgetsItEverywhere() throws {
        var mac = ScanSettings()
        mac.wifiScanner = try scanner()
        sync.push(from: ScanSettings(), to: mac)
        let phone = sync.reconciled(ScanSettings())
        #expect(phone.wifiScanner != nil)

        sync.push(from: mac, to: ScanSettings())
        #expect(sync.reconciled(phone).wifiScanner == nil)
    }

    @Test(arguments: [
        ("settings.paperSize", #""Papyrus""#), ("settings.resolution", "1200"),
        ("settings.wifiScanner", #"{"unknown":1}"#), ("settings.source", "not JSON"),
    ])
    func aValueFromANewerVersionIsLeftAlone(key: String, value: String) throws {
        var mine = ScanSettings()
        mine.wifiScanner = try scanner()
        mine.deskew = false
        store.entries["settings.deskew"] = Data("true".utf8)
        store.entries[key] = Data(value.utf8)
        let result = sync.reconciled(mine)
        #expect(result.paperSize == mine.paperSize)
        #expect(result.resolution == mine.resolution)
        #expect(result.source == mine.source)
        #expect(result.wifiScanner == mine.wifiScanner)
        // The rest still comes through, and theirs isn't overwritten.
        #expect(result.deskew)
        #expect(store.entries[key] == Data(value.utf8))
    }

    @Test func nothingIsWrittenWhenNothingDiffers() throws {
        var mac = ScanSettings()
        mac.wifiScanner = try scanner()
        mac.resolution = 200
        _ = sync.reconciled(mac)
        let writes = store.writes
        #expect(writes == 2)
        let again = sync.reconciled(mac)
        sync.push(from: again, to: again)
        #expect(store.writes == writes)
    }
}
