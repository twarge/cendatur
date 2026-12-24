import PhotosUI
import QuickLook
import SwiftUI

/// The scans so far, and the button for making another.
struct HomeView: View {
    @Environment(ScannerEngine.self) private var engine
    private let library = ScanLibrary.shared

    @State private var isShowingScan = false
    @State private var isShowingSettings = false
    @State private var isSettingUp = false
    @State private var isPhotographing = false
    @State private var isChoosingPhotos = false
    @State private var chosenPhotos: [PhotosPickerItem] = []
    @State private var previewed: URL?
    @State private var fetching: ScanDocument?
    @State private var problem: String?
    /// Nothing shows until a screenshot's documents are made: the script takes
    /// a screen that holds still as finished, but never a blank one.
    @State private var isStaging = ScreenshotMode.isOn

    var body: some View {
        NavigationStack {
            List {
                Section { scannerRow }
                if let current = engine.current, !current.pages.isEmpty || engine.isBusy {
                    Section("Current Scan") {
                        Button { isShowingScan = true } label: { currentRow(current) }
                            .foregroundStyle(.primary)
                    }
                }
                if !scans.isEmpty {
                    Section("Scans") {
                        ForEach(scans) { row($0) }
                            .onDelete { offsets in
                                for scan in offsets.map({ scans[$0] }) { delete(scan) }
                            }
                    }
                }
            }
            .overlay {
                if scans.isEmpty, engine.current == nil, engine.settings.wifiScanner != nil {
                    ContentUnavailableView(
                        "No Scans Yet", systemImage: "scanner",
                        description: Text("Load paper into the scanner and tap Scan."))
                }
            }
            .navigationTitle("Cendatur")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { isShowingSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Book", systemImage: "book.pages") {
                        Button("Photograph Book", systemImage: "camera") {
                            isPhotographing = true
                        }
                        Button("Choose Photos of Book", systemImage: "photo.on.rectangle") {
                            isChoosingPhotos = true
                        }
                        Picker("Page Size", selection: bookPaper) {
                            ForEach(BookPaper.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                    .disabled(engine.isBusy)
                }
                ToolbarItem(placement: .topBarTrailing) { ScanOptionsMenu() }
            }
            .safeAreaInset(edge: .bottom) {
                ScanButton {
                    guard engine.settings.wifiScanner != nil else {
                        isSettingUp = true
                        return
                    }
                    startScan()
                }
                .padding()
            }
            .refreshable {
                library.refresh()
                await engine.detectScanner()
            }
            .navigationDestination(isPresented: $isShowingScan) { ScanView() }
        }
        .sheet(isPresented: $isShowingSettings) { MobileSettingsView() }
        .sheet(isPresented: $isSettingUp) { WiFiSetupView() }
        .fullScreenCover(isPresented: $isPhotographing) {
            isShowingScan = !engine.pages.isEmpty
        } content: {
            BookCameraView()
        }
        .photosPicker(
            isPresented: $isChoosingPhotos, selection: $chosenPhotos,
            selectionBehavior: .ordered, matching: .images)
        .onChange(of: chosenPhotos) { _, photos in
            guard !photos.isEmpty else { return }
            chosenPhotos = []
            Task { await add(photos) }
        }
        .quickLookPreview($previewed)
        .alert("Something Went Wrong", isPresented: isPresented($problem)) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
        .onChange(of: engine.iCloudFolder) { library.refresh() }
        .onAppear {
            // A scan started with the scanner's button is worth looking at.
            engine.onHardwareScanStarted = {
                isShowingSettings = false
                isSettingUp = false
                isShowingScan = true
            }
        }
        .opacity(isStaging ? 0 : 1)
        .task { await stageScreenshot() }
    }

    /// Shows what `ScreenshotMode` asks for, once its fake scanner has made
    /// its documents.
    private func stageScreenshot() async {
        guard ScreenshotMode.isOn else { return }
        defer { isStaging = false }
        if ScreenshotMode.shot == .setup {
            isSettingUp = true
            return
        }
        _ = await ScreenshotMode.stage(engine: engine, library: library)
        isShowingScan = ScreenshotMode.shot == .scan
    }

    /// Everything saved, apart from what is still being worked on.
    private var scans: [ScanDocument] {
        let inFlight = Set(engine.inFlightURLs.map(\.standardizedFileURL))
        return library.documents.filter { !inFlight.contains($0.url.standardizedFileURL) }
    }

    private func startScan() {
        isShowingScan = true
        Task { await engine.scan() }
    }

    private var bookPaper: Binding<BookPaper> {
        Binding(
            get: { engine.settings.bookPaper }, set: { engine.settings.bookPaper = $0 })
    }

    /// Adds photos in the order they were chosen.
    private func add(_ photos: [PhotosPickerItem]) async {
        var sources: [BookPhoto.Source] = []
        for photo in photos {
            if let data = try? await photo.loadTransferable(type: Data.self) {
                sources.append(.data(data))
            }
        }
        guard !sources.isEmpty else {
            problem = "The photos couldn't be opened."
            return
        }
        isShowingScan = true
        await engine.addPhotos(sources)
    }

    // MARK: - Rows

    @ViewBuilder private var scannerRow: some View {
        if let scanner = engine.settings.wifiScanner {
            Button { Task { await engine.detectScanner() } } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(scanner.name)
                        Text(scannerDetail(scanner))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if engine.status == .detecting {
                        ProgressView()
                    } else {
                        Image(
                            systemName: engine.scannerPresent
                                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(engine.scannerPresent ? .green : .yellow)
                    }
                }
            }
            .foregroundStyle(.primary)
            .disabled(engine.isBusy)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Set Up Your Scanner").font(.headline)
                Text(
                    "Cendatur scans over Wi-Fi with a ScanSnap iX500 or iX1300 on the same "
                        + "network as this device. No computer is needed."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                Button("Find Scanners") { isSettingUp = true }
                    .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)
        }
    }

    private func scannerDetail(_ scanner: SavedWiFiScanner) -> String {
        if engine.status == .detecting { return "Looking for it…" }
        if case .scanning = engine.status { return "Scanning" }
        return engine.scannerPresent
            ? "\(scanner.modelName), ready" : "Not answering — tap to look again"
    }

    private func currentRow(_ document: ActiveDocument) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(document.displayName).lineLimit(1)
                Text(engine.activity ?? pageCount(document.pages.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
        }
        .contentShape(.rect)
    }

    private func row(_ scan: ScanDocument) -> some View {
        Button { Task { await open(scan) } } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(scan.name).lineLimit(1)
                    Text(scan.modified, format: .dateTime.day().month().year().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if fetching == scan {
                    ProgressView()
                } else if scan.isInCloudOnly {
                    Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary)
                }
            }
            .contentShape(.rect)
        }
        .foregroundStyle(.primary)
        .contextMenu {
            if !scan.isInCloudOnly { ShareLink(item: scan.url) }
            Button("Delete", systemImage: "trash", role: .destructive) { delete(scan) }
        }
    }

    private func open(_ scan: ScanDocument) async {
        fetching = scan
        let isHere = await library.makeAvailable(scan)
        guard fetching == scan else { return }  // another was tapped meanwhile
        fetching = nil
        if isHere {
            previewed = scan.url
        } else {
            problem = "“\(scan.name)” couldn't be downloaded from iCloud."
        }
    }

    private func delete(_ scan: ScanDocument) {
        do {
            try library.delete(scan)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func isPresented(_ text: Binding<String?>) -> Binding<Bool> {
        Binding(get: { text.wrappedValue != nil }, set: { if !$0 { text.wrappedValue = nil } })
    }
}

func pageCount(_ count: Int) -> String {
    count == 1 ? "1 page" : "\(count) pages"
}

/// Scan, or Stop while one is under way.
struct ScanButton: View {
    @Environment(ScannerEngine.self) private var engine
    let start: () -> Void

    var body: some View {
        if case .scanning(let page) = engine.status {
            Button(role: .destructive) { engine.cancelScan() } label: {
                Label("Stop — Page \(page)", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            Button(action: start) {
                Label("Scan", systemImage: "scanner").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(engine.isBusy)
        }
    }
}

/// What changes from one stack of paper to the next.
struct ScanOptionsMenu: View {
    @Environment(ScannerEngine.self) private var engine

    var body: some View {
        @Bindable var engine = engine
        Menu("Scan Options", systemImage: "slider.horizontal.3") {
            Picker("Paper", selection: $engine.settings.paperSize) {
                ForEach(PaperSize.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Sides", selection: $engine.settings.source) {
                ForEach(ScanSource.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Color", selection: $engine.settings.mode) {
                ForEach(ScanMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Resolution", selection: $engine.settings.resolution) {
                ForEach(ScanSettings.resolutions, id: \.self) { Text("\($0) dpi").tag($0) }
            }
            .pickerStyle(.menu)
        }
        .disabled(engine.isBusy)
    }
}
