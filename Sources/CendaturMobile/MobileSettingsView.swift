import SwiftUI

struct MobileSettingsView: View {
    @Environment(ScannerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var engine = engine
        NavigationStack {
            Form {
                WiFiScannerSection()
                Section("Scan") {
                    Picker("Sides", selection: $engine.settings.source) {
                        ForEach(ScanSource.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Color", selection: $engine.settings.mode) {
                        ForEach(ScanMode.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Resolution", selection: $engine.settings.resolution) {
                        ForEach(ScanSettings.resolutions, id: \.self) { Text("\($0) dpi").tag($0) }
                    }
                    Picker("Paper", selection: $engine.settings.paperSize) {
                        ForEach(PaperSize.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Section("Cleanup") {
                    Toggle("Straighten pages", isOn: $engine.settings.deskew)
                    // Auto always crops to the sheet, so under Auto it shows on.
                    Toggle(
                        "Crop to sheet",
                        isOn: Binding(
                            get: {
                                engine.settings.autocrop || engine.settings.paperSize == .auto
                            },
                            set: { engine.settings.autocrop = $0 })
                    )
                    .disabled(engine.settings.paperSize == .auto)
                    Toggle("Skip blank pages", isOn: $engine.settings.skipBlankPages)
                    Toggle("Auto-rotate pages upright", isOn: $engine.settings.autoRotate)
                    Picker("Contrast", selection: $engine.settings.contrast) {
                        ForEach(ScanContrast.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .disabled(engine.settings.mode == .lineart)
                }
                Section {
                    if engine.iCloudFolder != nil {
                        Toggle("Save to iCloud Drive", isOn: $engine.settings.prefersICloud)
                    }
                    Toggle("Combine scans into one document", isOn: $engine.settings.appendScans)
                    Picker("Compression", selection: $engine.settings.compression) {
                        ForEach(PDFCompression.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Make scans searchable", isOn: $engine.settings.searchableText)
                    Toggle("Suggest a name from the document", isOn: $engine.settings.suggestNames)
                } header: {
                    Text("Saving")
                } footer: {
                    Text(
                        "Scans are saved in \(engine.destinationDisplay), in the Files app. "
                            + "Pages are read on this device and sent nowhere.")
                }
                Section {
                    LabeledContent("Version", value: Self.version)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .disabled(engine.isBusy)
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(version) (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}
