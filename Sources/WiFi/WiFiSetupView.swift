import SwiftUI

/// The Wi-Fi scanner in Settings: the one in use, or a way to choose one.
struct WiFiScannerSection: View {
    @Environment(ScannerEngine.self) private var engine
    @State private var sheet: Sheet?

    private enum Sheet: Identifiable {
        case find, network
        var id: Self { self }
    }

    var body: some View {
        @Bindable var engine = engine
        Section("Wi-Fi Scanner") {
            if let scanner = engine.settings.wifiScanner {
                LabeledContent {
                    Button("Forget", role: .destructive) { engine.forgetWiFiScanner() }
                        .disabled(engine.isBusy)
                } label: {
                    Text(scanner.name)
                    Text("\(scanner.modelName), \(scanner.address.description)")
                }
                Toggle("Start scanning with its Scan button", isOn: $engine.settings.wifiButton)
                Text(
                    "Keeps the scanner reserved while Cendatur is open, "
                        + "so no other device can scan with it."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if engine.settings.wifiScanner != nil, engine.iCloudFolder != nil {
                Text(
                    "Your other devices with Cendatur get this scanner through iCloud, "
                        + "and forget it when you forget it here."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Button(engine.settings.wifiScanner == nil ? "Set Up a Scanner…" : "Change Scanner…") {
                sheet = .find
            }
            .disabled(engine.isBusy)
            #if os(macOS)
            if engine.isPluggedIn {
                Button("Put the Scanner on Wi-Fi…") { sheet = .network }
                    .disabled(engine.isBusy)
            }
            Text(
                engine.isPluggedIn
                    ? "Used while no scanner is plugged in."
                    : "Used while no scanner is plugged in. Plug one in to put it on your network.")
                .font(.caption)
                .foregroundStyle(.secondary)
            #endif
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .find: WiFiSetupView()
            case .network:
                #if os(macOS)
                NetworkSetupView { self.sheet = .find }
                #endif
            }
        }
    }
}

/// Finds a scanner on the network and gets this device let in to it.
struct WiFiSetupView: View {
    @Environment(ScannerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    @State private var found: [WiFiScannerInfo] = []
    @State private var isSearching = false
    /// Changed to search again.
    @State private var search = 0
    @State private var address = ""
    /// The scanner at the typed address is being asked who it is.
    @State private var isAsking = false
    @State private var checking: WiFiScannerInfo?
    @State private var problem: String?
    @State private var askingPassword: WiFiScannerInfo?
    @State private var wasPasswordWrong = false
    @State private var password = ""
    @State private var unregistered: WiFiScannerInfo?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(found, id: \.address) { scanner in
                        Button {
                            Task { await use(scanner) }
                        } label: {
                            row(scanner)
                        }
                        .disabled(scanner.model == nil || checking != nil)
                    }
                    // As many rows once the search is over as during it, so that
                    // nothing below moves from under a finger.
                    if found.isEmpty {
                        Text(isSearching ? "Looking for scanners…" : "No scanners found")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Search Again") { search += 1 }
                            .disabled(isSearching)
                        Spacer()
                        if isSearching { ProgressView().controlSize(.small) }
                    }
                } header: {
                    Text("On This Network")
                } footer: {
                    Text(
                        "The scanner has to be switched on and joined to the same network: "
                            + "hold its Wi-Fi or WPS button, then press WPS on your router. "
                            + Self.usbHint
                            + "Cendatur also needs permission to use the local network, "
                            + "in \(Self.settingsPath).")
                }
                Section {
                    TextField("IP address", text: $address, prompt: Text(verbatim: "192.168.1.20"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.go)
                        #endif
                        .onSubmit { Task { await useAddress() } }
                    HStack {
                        Button("Connect") { Task { await useAddress() } }
                            .disabled(
                                IPv4Address(typedAddress) == nil || checking != nil || isAsking)
                        Spacer()
                        if isAsking { ProgressView().controlSize(.small) }
                    }
                } header: {
                    Text("By Address")
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Set Up a Wi-Fi Scanner")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 480)
        #endif
        .task(id: search) { await lookAround() }
        .alert(
            wasPasswordWrong ? "That Password Didn't Work" : "Scanner Password",
            isPresented: isPresented($askingPassword), presenting: askingPassword
        ) { scanner in
            TextField("Password", text: $password)
                .autocorrectionDisabled()
            Button("Connect") {
                let typed = password
                Task { await use(scanner, password: typed) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { scanner in
            Text(
                "Enter the password of \(scanner.name). Unless it has been changed, it's the "
                    + "last four digits of the serial number on the scanner's label.")
        }
        .alert(
            "Register With This Scanner?", isPresented: isPresented($unregistered),
            presenting: unregistered
        ) { scanner in
            Button("Register") {
                Task { await use(scanner, registering: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { scanner in
            Text(
                "\(scanner.name) hasn't been set up with a computer, and needs to be before it "
                    + "takes scans over Wi-Fi. Cendatur can do that by storing an ID in it.")
        }
    }

    private func row(_ scanner: WiFiScannerInfo) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(scanner.name)
                Text(detail(of: scanner))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if checking?.address == scanner.address { ProgressView().controlSize(.small) }
        }
        .contentShape(.rect)
    }

    private func detail(of scanner: WiFiScannerInfo) -> String {
        if scanner.model == nil { return "\(scanner.modelName) — not supported over Wi-Fi" }
        if scanner.isInUseOverUSB { return "\(scanner.modelName) — plugged in to a computer" }
        return "\(scanner.modelName), \(scanner.address.description)"
    }

    #if os(macOS)
    private static let usbHint = "Or plug it in, and Settings can put it on the network. "
    private static let settingsPath = "System Settings ▸ Privacy & Security ▸ Local Network"
    #else
    private static let usbHint = ""
    private static let settingsPath = "Settings ▸ Privacy & Security ▸ Local Network"
    #endif

    private func isPresented(_ item: Binding<WiFiScannerInfo?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    // MARK: - Finding

    private func lookAround() async {
        #if os(iOS)
        // A screenshot shows its own scanner, not whichever are nearby.
        if let scanner = ScreenshotMode.wifiScanner {
            list(scanner)
            return
        }
        #endif
        isSearching = true
        problem = nil
        // Each one is listed as it answers, not when the search is over.
        let (answers, answered) = AsyncStream.makeStream(of: WiFiScannerInfo.self)
        async let everything = WiFiDiscovery.scanners(timeout: .seconds(8)) { scanner in
            answered.yield(scanner)
            return false
        }
        let listing = Task {
            for await scanner in answers { list(scanner) }
        }
        _ = await everything
        answered.finish()
        await listing.value
        if !Task.isCancelled { isSearching = false }
    }

    private func list(_ scanner: WiFiScannerInfo) {
        if let index = found.firstIndex(where: { $0.address == scanner.address }) {
            found[index] = scanner
        } else {
            found.append(scanner)
        }
    }

    private var typedAddress: String {
        address.trimmingCharacters(in: .whitespaces)
    }

    private func useAddress() async {
        guard let address = IPv4Address(typedAddress), !isAsking, checking == nil else { return }
        problem = nil
        isAsking = true
        let scanner = await WiFiDiscovery.scanners(
            known: [address], searching: false, timeout: .seconds(4), until: { _ in true }
        ).first
        isAsking = false
        guard let scanner else {
            problem = WiFiError.noAnswer.localizedDescription
            return
        }
        list(scanner)
        await use(scanner)
    }

    // MARK: - Getting in

    private func use(
        _ scanner: WiFiScannerInfo, password typed: String? = nil, registering: Bool = false
    ) async {
        problem = nil
        checking = scanner
        defer { checking = nil }
        // The iX1300 needs the password to register too, if it has one.
        let password = typed ?? (registering && !password.isEmpty ? password : nil)
        do {
            try await engine.useWiFiScanner(
                scanner, password: password, registering: registering)
            dismiss()
        } catch WiFiError.passwordNeeded {
            wasPasswordWrong = false
            askingPassword = scanner
        } catch WiFiError.passwordWrong {
            // A factory password that has been changed isn't the user's mistake.
            wasPasswordWrong = typed != nil
            askingPassword = scanner
        } catch WiFiError.needsRegistration where !registering {
            unregistered = scanner
        } catch {
            problem = error.localizedDescription
        }
    }
}
