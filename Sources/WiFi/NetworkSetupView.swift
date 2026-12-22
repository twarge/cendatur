import SwiftUI

/// Puts the scanner that is plugged in on a Wi-Fi network, and has Cendatur
/// scan over it from then on.
struct NetworkSetupView: View {
    @Environment(ScannerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    /// Goes on to `WiFiSetupView`, which knows how to ask for whatever else
    /// the scanner wants before it lets this Mac in.
    let findScanner: () -> Void

    private enum Stage: Equatable {
        case reading, choosing, joining, connecting
        /// On the network. `isReady` when Cendatur can scan over it too.
        case joined(network: String, isReady: Bool)
    }

    @State private var stage = Stage.reading
    @State private var current: NetworkSetup.State?
    @State private var networks: [NetworkSetup.Network] = []
    /// The chosen network's name; empty for one typed in.
    @State private var choice = ""
    @State private var otherName = ""
    @State private var password = ""
    @State private var problem: String?
    /// Changed to read the scanner again.
    @State private var reading = 0

    var body: some View {
        NavigationStack {
            Form {
                switch stage {
                case .joined(let network, let isReady): outcome(network, isReady: isReady)
                default: chooser
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Put the Scanner on Wi-Fi")
            .toolbar { buttons }
        }
        .frame(width: 460, height: 400)
        .task(id: reading) { await read() }
        // A join under way is left to finish: cut short, it could leave the
        // scanner on neither network.
        .interactiveDismissDisabled(isWorking)
    }

    @ViewBuilder private var chooser: some View {
        Section {
            LabeledContent("Now") {
                Text(currentNetwork).foregroundStyle(.secondary)
            }
            Picker("Network", selection: $choice) {
                ForEach(networks) { network in
                    Text(network.isSupported ? network.name : "\(network.name) (not supported)")
                        .tag(network.name)
                        .selectionDisabled(!network.isSupported)
                }
                Divider()
                Text("Other…").tag("")
            }
            if choice.isEmpty {
                TextField("Network name", text: $otherName).autocorrectionDisabled()
            }
            if !network.isOpen {
                SecureField("Password", text: $password).onSubmit(join)
            }
            HStack {
                Button("Look Again") { reading += 1 }
                Spacer()
                if isWorking {
                    Text(progress).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                }
            }
        } footer: {
            Text(
                "The scanner remembers one network, so this replaces the one it has. "
                    + "The password goes to the scanner over USB and Cendatur doesn't keep it.")
        }
        .disabled(isWorking)
    }

    private func outcome(_ network: String, isReady: Bool) -> some View {
        Section {
            Label("The scanner is on \(network)", systemImage: "wifi")
            Text(
                isReady
                    ? "Unplug it whenever you like: Cendatur then scans over Wi-Fi."
                    : "One more step: find it on the network, so that Cendatur can scan with it."
            )
            .foregroundStyle(.secondary)
        }
    }

    @ToolbarContentBuilder private var buttons: some ToolbarContent {
        if case .joined(_, let isReady) = stage {
            ToolbarItem(placement: .confirmationAction) {
                if isReady {
                    Button("Done") { dismiss() }
                } else {
                    Button("Find Scanner…", action: findScanner)
                }
            }
            if !isReady {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(isWorking)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Join", action: join).disabled(!canJoin)
            }
        }
    }

    // MARK: - State

    private var isWorking: Bool {
        [.reading, .joining, .connecting].contains(stage)
    }

    private var progress: String {
        switch stage {
        case .joining: "Joining \(network.name)…"
        case .connecting: "Connecting over Wi-Fi…"
        default: "Asking the scanner…"
        }
    }

    private var currentNetwork: String {
        guard let current else { return "—" }
        if current.network.isEmpty { return "Not set up" }
        return current.address == nil ? "\(current.network), not connected" : current.network
    }

    private var network: NetworkSetup.Network {
        networks.first { $0.name == choice } ?? NetworkSetup.Network(name: otherName)
    }

    private var canJoin: Bool {
        stage == .choosing && !network.name.isEmpty && network.isSupported
            && (network.isOpen || !password.isEmpty)
    }

    // MARK: - Steps

    private func read() async {
        stage = .reading
        problem = nil
        do {
            let overview = try await engine.withScannerForNetworkSetup {
                try await NativeScanner.shared.readNetworks()
            }
            current = overview.state
            networks = overview.networks ?? []
            if !networks.contains(where: { $0.name == choice }) {
                choice = networks.first { $0.name == overview.state.network }?.name
                    ?? networks.first { $0.isSupported }?.name ?? ""
            }
        } catch {
            problem = error.localizedDescription
        }
        stage = .choosing
    }

    private func join() {
        guard canJoin else { return }
        let network = network
        let password = password
        stage = .joining
        problem = nil
        // Not tied to the view: once begun, a join is seen through.
        Task {
            do {
                let state = try await engine.withScannerForNetworkSetup {
                    try await NativeScanner.shared.joinNetwork(network, password: password)
                }
                self.password = ""
                current = state
                stage = .connecting
                let isReady = await engine.useScannerJustJoined(at: state.address)
                stage = .joined(network: network.name, isReady: isReady)
            } catch {
                problem = error.localizedDescription
                stage = .choosing
            }
        }
    }
}
