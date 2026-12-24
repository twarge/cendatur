import Foundation

/// Where synced settings are kept: iCloud's key-value store, or a stand-in
/// for it in tests.
protocol SettingsStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

extension NSUbiquitousKeyValueStore: SettingsStore {}

/// Keeps the settings that are about scanning the same on all of the user's
/// devices, the Wi-Fi scanner among them.
///
/// Each setting is an entry of its own, so changes made to different settings
/// on two devices both last; of two changes to the same one, iCloud keeps the
/// later. A device writes only what its user changes, and once, when it first
/// syncs, whatever it has that differs from the defaults and iCloud lacks. So
/// a new device takes on the others' settings rather than resetting them.
struct SettingsSync {
    /// Left out is what belongs to one device: its folders, the menu bar and
    /// login item, the first-run prompt, and both Scan button settings. Were
    /// the Wi-Fi one shared, every device would try to hold the scanner.
    static let fields = [
        "source", "mode", "contrast", "resolution", "paperSize", "deskew", "autocrop",
        "skipBlankPages", "autoRotate", "wifiScanner", "appendScans", "suggestNames",
        "compression", "searchableText", "bookPaper",
    ]

    let store: any SettingsStore

    private static func key(_ field: String) -> String { "settings.\(field)" }

    /// Tells the other devices what changed here.
    func push(from old: ScanSettings, to new: ScanSettings) {
        let before = Self.values(of: old)
        let after = Self.values(of: new)
        for field in Self.fields where before[field] != after[field] {
            write(after[field], to: field)
        }
    }

    /// `settings` with what the other devices have set. What this one has and
    /// they don't is passed on to them.
    func reconciled(_ settings: ScanSettings) -> ScanSettings {
        var result = settings
        let ours = Self.values(of: settings)
        let defaults = Self.values(of: ScanSettings())
        for field in Self.fields {
            if let theirs = store.data(forKey: Self.key(field)) {
                if theirs != ours[field] {
                    result = Self.replacing(field, with: theirs, in: result) ?? result
                }
            } else if ours[field] != defaults[field] {
                write(ours[field], to: field)
            }
        }
        return result
    }

    private func write(_ value: Data?, to field: String) {
        guard let value, store.data(forKey: Self.key(field)) != value else { return }
        store.set(value, forKey: Self.key(field))
    }

    // MARK: - One setting at a time

    private static let null = Data("null".utf8)

    /// Each synced setting as JSON; `null` for one that isn't set.
    private static func values(of settings: ScanSettings) -> [String: Data] {
        let object = object(of: settings)
        return Dictionary(
            uniqueKeysWithValues: fields.map { field in
                let value = object[field].flatMap {
                    try? JSONSerialization.data(
                        withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys])
                }
                return (field, value ?? null)
            })
    }

    private static func object(of settings: ScanSettings) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(settings),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    /// nil when this version can't make sense of the value, as when a newer
    /// one has added a choice. The setting then stays as it is here.
    private static func replacing(
        _ field: String, with value: Data, in settings: ScanSettings
    ) -> ScanSettings? {
        var object = object(of: settings)
        if value == null {
            object[field] = nil
        } else {
            guard
                let new = try? JSONSerialization.jsonObject(
                    with: value, options: .fragmentsAllowed)
            else { return nil }
            object[field] = new
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
            let result = try? JSONDecoder().decode(ScanSettings.self, from: data)
        else { return nil }
        // An unreadable scanner decodes as none, which isn't what was meant.
        if field == "wifiScanner", value != null, result.wifiScanner == nil { return nil }
        if field == "resolution", !ScanSettings.resolutions.contains(result.resolution) {
            return nil
        }
        return result
    }
}
