// AVCaptureSession isn't Sendable, but starting and stopping it block, and
// AVFoundation asks for both to be done off the main thread. They're made on
// `queue`, one at a time, once the session is set up; nothing else uses it
// from there.
@preconcurrency import AVFoundation
import CoreImage
import Foundation
import Synchronization

/// A webcam, a Sony camera in USB Streaming mode, an iPhone near a Mac, or the
/// device's own camera. From github.com/twarge/profiler, with stills added.
@MainActor
final class VideoCamera: NSObject, BookCamera {
    var onFrame: (@Sendable (CGImage) -> Void)? {
        get { tap.onFrame }
        set { tap.onFrame = newValue }
    }
    var onProblem: ((String?) -> Void)?

    private let device: AVCaptureDevice
    private let session = AVCaptureSession()
    private let video = AVCaptureVideoDataOutput()
    private let photo = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "com.twarge.cendatur.camera")
    private let tap = FrameTap()
    #if os(iOS)
    private var rotation: AVCaptureDevice.RotationCoordinator?
    #endif

    static var devices: [AVCaptureDevice] {
        #if os(macOS)
        let types: [AVCaptureDevice.DeviceType] = [
            .external, .continuityCamera, .builtInWideAngleCamera,
        ]
        let position = AVCaptureDevice.Position.unspecified
        #else
        let types: [AVCaptureDevice.DeviceType] = [.external, .builtInWideAngleCamera]
        let position = AVCaptureDevice.Position.unspecified
        #endif
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: position
        ).devices.filter { $0.position != .front }
    }

    init(device: AVCaptureDevice) {
        self.device = device
    }

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            #if os(macOS)
            let place = "System Settings ▸ Privacy & Security ▸ Camera"
            #else
            let place = "Settings ▸ Privacy & Security ▸ Camera"
            #endif
            throw CameraError("Cendatur isn't allowed to use the camera. Allow it in \(place).")
        }
        try configure()
        observe()
        #if os(macOS)
        // Starting puts back a format of the session's own choosing unless
        // the device is locked throughout.
        let isLocked = useSharpestFormat()
        #endif
        await run { if !$0.isRunning { $0.startRunning() } }
        #if os(macOS)
        if isLocked { device.unlockForConfiguration() }
        #endif
        allowLargestPhotos()
        guard session.isRunning else {
            throw CameraError("\(device.localizedName) didn't start. Another app may be using it.")
        }
    }

    func stop() async {
        NotificationCenter.default.removeObserver(self)
        await run { if $0.isRunning { $0.stopRunning() } }
    }

    private func run(_ body: @escaping @Sendable (AVCaptureSession) -> Void) async {
        let session = session
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                body(session)
                done.resume()
            }
        }
    }

    private func configure() throws {
        guard session.inputs.isEmpty else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CameraError("\(device.localizedName) can't be used.")
        }
        session.addInput(input)
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        video.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(tap, queue: queue)
        guard session.canAddOutput(photo), session.canAddOutput(video) else {
            throw CameraError("\(device.localizedName) can't take pictures.")
        }
        session.addOutput(photo)
        session.addOutput(video)
        photo.maxPhotoQualityPrioritization = .quality

        #if os(iOS)
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        self.rotation = rotation
        turn(to: rotation.videoRotationAngleForHorizonLevelPreview, video)
        #endif
    }

    private static func area(_ size: CMVideoDimensions) -> Int { Int(size.width) * Int(size.height) }

    #if os(macOS)
    /// As sharp as it goes: a score's staff lines are a seventh of a
    /// millimetre thick.
    ///
    /// - Returns: whether the device is locked, and to be unlocked once the
    ///   session has started.
    private func useSharpestFormat() -> Bool {
        let sharpest = device.formats.max {
            Self.area($0.formatDescription.dimensions) < Self.area($1.formatDescription.dimensions)
        }
        guard let sharpest, (try? device.lockForConfiguration()) != nil else { return false }
        device.activeFormat = sharpest
        return true
    }
    #endif

    /// Asks for the largest photos the format in use can give. Any other size
    /// is refused with an exception, which Swift can't catch, and the format
    /// can change behind our back.
    private func allowLargestPhotos() {
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
        guard let most = sizes.max(by: { Self.area($0) < Self.area($1) }),
            most.width != photo.maxPhotoDimensions.width
                || most.height != photo.maxPhotoDimensions.height
        else { return }
        photo.maxPhotoDimensions = most
    }

    #if os(iOS)
    private func turn(to angle: CGFloat, _ output: AVCaptureOutput) {
        guard let connection = output.connection(with: .video),
            connection.isVideoRotationAngleSupported(angle)
        else { return }
        connection.videoRotationAngle = angle
    }
    #endif

    func takePhoto() async throws -> Data {
        guard session.isRunning else { throw CameraError("The camera isn't running.") }
        #if os(iOS)
        if let rotation {
            turn(to: rotation.videoRotationAngleForHorizonLevelCapture, photo)
            turn(to: rotation.videoRotationAngleForHorizonLevelPreview, video)
        }
        #endif
        guard photo.connection(with: .video)?.isActive == true else {
            throw CameraError("The camera isn't ready. Try again.")
        }
        allowLargestPhotos()
        let settings = AVCapturePhotoSettings()
        settings.maxPhotoDimensions = photo.maxPhotoDimensions
        settings.photoQualityPrioritization = photo.maxPhotoQualityPrioritization
        let catcher = PhotoCatcher()
        return try await withCheckedThrowingContinuation { continuation in
            catcher.continuation.withLock { $0 = continuation }
            // The output lets go of its delegate, so the settings' ID keeps it.
            catchers[settings.uniqueID] = catcher
            catcher.onFinish = { [weak self] in
                Task { @MainActor in self?.catchers[settings.uniqueID] = nil }
            }
            photo.capturePhoto(with: settings, delegate: catcher)
        }
    }

    private var catchers: [Int64: PhotoCatcher] = [:]

    // MARK: - Interruptions

    private func observe() {
        let center = NotificationCenter.default
        center.removeObserver(self)
        center.addObserver(
            self, selector: #selector(wasInterrupted),
            name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(
            self, selector: #selector(interruptionEnded),
            name: AVCaptureSession.interruptionEndedNotification, object: session)
        center.addObserver(
            self, selector: #selector(failed(_:)),
            name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(
            self, selector: #selector(wasDisconnected),
            name: AVCaptureDevice.wasDisconnectedNotification, object: device)
    }

    // These come on whatever thread AVFoundation likes.

    @objc private nonisolated func wasInterrupted() {
        report("The camera is paused: another app may be using it.")
    }

    @objc private nonisolated func interruptionEnded() { report(nil) }

    @objc private nonisolated func failed(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        report("The camera stopped. \(error?.localizedDescription ?? "")")
    }

    @objc private nonisolated func wasDisconnected() { report("The camera was disconnected.") }

    private nonisolated func report(_ problem: String?) {
        Task { @MainActor [weak self] in self?.onProblem?(problem) }
    }
}

/// Passes on a dozen frames a second, small enough to show and to watch for
/// page turns by.
private nonisolated final class FrameTap: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    Sendable
{
    private struct State {
        var onFrame: (@Sendable (CGImage) -> Void)?
        var lastFrame = CMTime.negativeInfinity
    }

    private let state = Mutex(State())
    private let context = CIContext(options: [.cacheIntermediates: false])

    var onFrame: (@Sendable (CGImage) -> Void)? {
        get { state.withLock { $0.onFrame } }
        set { state.withLock { $0.onFrame = newValue } }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let time = sampleBuffer.presentationTimeStamp
        let onFrame = state.withLock { state -> (@Sendable (CGImage) -> Void)? in
            guard (time - state.lastFrame).seconds > 0.08 else { return nil }
            state.lastFrame = time
            return state.onFrame
        }
        guard let onFrame, let buffer = sampleBuffer.imageBuffer else { return }
        let image = CIImage(cvImageBuffer: buffer)
        let scale = min(1, 1400 / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let frame = context.createCGImage(small, from: small.extent.integral) else { return }
        onFrame(frame)
    }
}

/// Waits for one photo.
private nonisolated final class PhotoCatcher: NSObject, AVCapturePhotoCaptureDelegate,
    @unchecked Sendable
{
    let continuation = Mutex<CheckedContinuation<Data, Error>?>(nil)
    /// Set once, before the photo is asked for.
    var onFinish: (@Sendable () -> Void)?

    func photoOutput(
        _ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let data = photo.fileDataRepresentation() {
            finish(.success(data))
        } else {
            finish(.failure(error ?? CameraError("The photo couldn't be read.")))
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?
    ) {
        // Only counts if no photo came: a photo that fails may never be
        // delivered to the method above.
        finish(.failure(error ?? CameraError("The camera took no photo.")))
        onFinish?()
    }

    private func finish(_ result: Result<Data, Error>) {
        let waiting = continuation.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
        waiting?.resume(with: result)
    }
}
