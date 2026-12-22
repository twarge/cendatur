import Foundation
import Security

/// The scanner chosen for scanning over Wi-Fi: enough to find it again. Its
/// address may have changed by then; its MAC address won't have.
nonisolated struct SavedWiFiScanner: Codable, Equatable, Sendable {
    var mac: Data
    var name: String
    var modelName: String
    var address: IPv4Address

    init(_ scanner: WiFiScannerInfo) {
        mac = scanner.mac
        name = scanner.name
        modelName = scanner.modelName
        address = scanner.address
    }

    /// Finds it, first where it was last seen and then anywhere on the network.
    func locate(searching: Bool) async -> WiFiScannerInfo? {
        let mac = mac
        let isThisOne: @Sendable (WiFiScannerInfo) -> Bool = { $0.mac == mac }
        if let found = await WiFiDiscovery.scanners(
            known: [address], searching: false, timeout: .seconds(3), until: isThisOne
        ).first(where: isThisOne) {
            return found
        }
        guard searching, !Task.isCancelled else { return nil }
        return await WiFiDiscovery.scanners(until: isThisOne).first(where: isThisOne)
    }
}

/// Passwords typed in for scanners, in the Keychain, and in iCloud Keychain
/// where there is one, so that a scanner set up on one device works on the
/// others. A factory password isn't stored: the scanner's name gives it away
/// each time.
nonisolated enum WiFiPassword {
    private static func query(_ mac: Data, synced: Bool) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "Cendatur scanner password",
            kSecAttrAccount: mac.map { String(format: "%02x", $0) }.joined(separator: ":"),
            kSecAttrSynchronizable: synced,
        ]
    }

    static func read(for mac: Data) -> String? {
        for synced in [true, false] {
            var request = query(mac, synced: synced)
            request[kSecReturnData] = true
            var item: CFTypeRef?
            if SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
                let data = item as? Data {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    /// Replaces the stored password; nil forgets it, on every device.
    static func store(_ password: String?, for mac: Data) {
        for synced in [true, false] {
            SecItemDelete(query(mac, synced: synced) as CFDictionary)
        }
        guard let password else { return }
        // Builds without a provisioning profile can't use iCloud Keychain, and
        // keep it on this device.
        for synced in [true, false] {
            var item = query(mac, synced: synced)
            item[kSecValueData] = Data(password.utf8)
            if SecItemAdd(item as CFDictionary, nil) == errSecSuccess { return }
        }
    }
}
