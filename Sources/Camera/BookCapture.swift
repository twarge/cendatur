@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import Observation

/// The camera window's side of things: which cameras there are, what the one
/// in use sees, and the photos it takes for the engine.
@MainActor
@Observable
final class BookCapture {
    struct Choice: Identifiable, Hashable {
        enum Kind { case video, sony }
        let id: String
        let name: String
        let kind: Kind
    }

    private(set) var choices: [Choice] = []
    private(set) var frame: CGImage?
    private(set) var problem: String?
    private(set) var isStarting = false
    private(set) var isTakingPhoto = false
    private(set) var photoCount = 0
    var isAutomatic = false {
        didSet { watcher = isAutomatic ? PageTurnWatcher() : nil }
    }

    /// The camera in use. Setting it changes over.
    var selectedID: String? {
        didSet {
            guard selectedID != oldValue else { return }
            UserDefaults.standard.set(selectedID, forKey: Self.lastCameraKey)
            changeCamera()
        }
    }

    @ObservationIgnored private let engine: ScannerEngine
    @ObservationIgnored private let transport = PTPTransport()
    @ObservationIgnored private var camera: (any BookCamera)?
    @ObservationIgnored private var changing: Task<Void, Never>?
    @ObservationIgnored private var watcher: PageTurnWatcher?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    private static let lastCameraKey = "bookCamera"

    init(engine: ScannerEngine) {
        self.engine = engine
    }

    var canTakePhoto: Bool { frame != nil && !isTakingPhoto && !engine.isBusy }

    // MARK: - Cameras

    func open() {
        photoCount = 0
        transport.onDevicesChanged = { [weak self] _ in self?.listCameras() }
        transport.startBrowsing()
        for name in [
            AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification,
        ] {
            observers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                    [weak self] _ in
                    Task { @MainActor in self?.listCameras() }
                })
        }
        listCameras()
    }

    /// Leaves the cameras to whoever wants them next. A Sony left with its
    /// session open can't be opened again until it's unplugged.
    func close() async {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        transport.onDevicesChanged = nil
        isAutomatic = false
        changing?.cancel()
        await changing?.value
        await camera?.stop()
        camera = nil
        frame = nil
        transport.stopBrowsing()
        engine.finishPhotos()
    }

    private func listCameras() {
        let sony = transport.discovered.filter(\.isSony)
            .map { Choice(id: $0.id, name: "\($0.name) (PC Remote)", kind: .sony) }
        let video = VideoCamera.devices
            .map { Choice(id: $0.uniqueID, name: $0.localizedName, kind: .video) }
        choices = sony + video
        if let selectedID, choices.contains(where: { $0.id == selectedID }) { return }
        let last = UserDefaults.standard.string(forKey: Self.lastCameraKey)
        selectedID = (choices.first { $0.id == last } ?? choices.first)?.id
    }

    private func changeCamera() {
        let choice = choices.first { $0.id == selectedID }
        let earlier = changing
        earlier?.cancel()
        frame = nil
        problem = nil
        changing = Task { [weak self] in
            await earlier?.value
            guard let self else { return }
            await camera?.stop()
            camera = nil
            guard !Task.isCancelled, let choice, let next = makeCamera(choice) else { return }
            isStarting = true
            defer { isStarting = false }
            next.onFrame = { [weak self] image in
                Task { @MainActor in self?.show(image, from: choice.id) }
            }
            next.onProblem = { [weak self] in self?.problem = $0 }
            camera = next
            do {
                try await next.start()
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func makeCamera(_ choice: Choice) -> (any BookCamera)? {
        switch choice.kind {
        case .sony:
            SonyCamera(transport: transport, cameraID: choice.id)
        case .video:
            VideoCamera.devices.first { $0.uniqueID == choice.id }.map(VideoCamera.init)
        }
    }

    // MARK: - Photos

    private func show(_ image: CGImage, from id: String) {
        guard id == selectedID, camera != nil else { return }
        frame = image
        let isTime = watcher?.see(image, at: ProcessInfo.processInfo.systemUptime) ?? false
        if isTime { Task { await photograph() } }
    }

    func takePhoto() async {
        watcher?.notePhotograph()
        await photograph()
    }

    private func photograph() async {
        guard canTakePhoto, let camera else { return }
        isTakingPhoto = true
        problem = nil
        defer { isTakingPhoto = false }
        do {
            let photo = try await camera.takePhoto()
            photoCount += 1
            await engine.addPhotos([.data(photo)], isLastBatch: false)
        } catch {
            problem = error.localizedDescription
        }
    }
}
