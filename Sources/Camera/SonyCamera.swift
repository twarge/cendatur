import CoreGraphics
import Foundation
import ImageIO

/// A Sony camera in PC Remote mode: its live view to aim by, and full-size
/// pictures taken with its own shutter.
///
/// The connection comes from github.com/twarge/profiler, which needs live view
/// alone. Taking a picture follows libgphoto2's `camera_sony_capture`.
@MainActor
final class SonyCamera: BookCamera {
    var onFrame: (@Sendable (CGImage) -> Void)?
    var onProblem: ((String?) -> Void)?

    private let transport: PTPTransport
    private let cameraID: String
    private var session: SonySession?
    private var liveView: Task<Void, Never>?

    /// - Parameter transport: shared with whatever lists the cameras, as only
    ///   the browser that found one can open it.
    init(transport: PTPTransport, cameraID: String) {
        self.transport = transport
        self.cameraID = cameraID
    }

    func start() async throws {
        transport.onDisconnect = { [weak self] in
            self?.liveView?.cancel()
            self?.session = nil
            self?.onProblem?("The camera was disconnected.")
        }
        // A camera just plugged in is often still busy, and a handshake left
        // half done spoils the next one, so each try starts from nothing.
        var failure: Error?
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                try await transport.openSession(cameraID: cameraID)
                try await Task.sleep(for: .milliseconds(250))
                let session = SonySession(transport: transport)
                try await session.connect()
                self.session = session
                startLiveView()
                return
            } catch {
                failure = error
                transport.closeSession()
                try await Task.sleep(for: .milliseconds(600 * attempt))
            }
        }
        throw failure ?? PTPError.notConnected
    }

    func stop() async {
        transport.onDisconnect = nil
        await stopLiveView()
        session = nil
        transport.closeSession()
    }

    func takePhoto() async throws -> Data {
        guard let session else { throw PTPError.notConnected }
        // One conversation at a time: the camera loses its place if live view
        // asks for a frame between pressing the shutter and letting it go.
        await stopLiveView()
        defer { if self.session != nil { startLiveView() } }
        return try await session.takePicture()
    }

    private func stopLiveView() async {
        liveView?.cancel()
        // Closing the session with a request unanswered can leave the camera
        // deaf until it's plugged in again.
        await liveView?.value
        liveView = nil
    }

    private func startLiveView() {
        liveView = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, let session = self.session else { return }
                do {
                    let jpeg = try await session.liveViewJPEG()
                    if failures >= 5 { self.onProblem?(nil) }
                    failures = 0
                    await Self.deliver(jpeg, to: self.onFrame)
                } catch {
                    failures += 1
                    if failures == 5 { self.onProblem?(error.localizedDescription) }
                }
                try? await Task.sleep(for: .milliseconds(min(80 + 50 * failures, 500)))
            }
        }
    }

    @concurrent
    private nonisolated static func deliver(
        _ jpeg: Data, to onFrame: (@Sendable (CGImage) -> Void)?
    ) async {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return }
        onFrame?(image)
    }
}

/// The conversation itself: handshake, properties, live view and the shutter.
///
/// Sony's property descriptors differ from ISO 15740 in having a second
/// mutability byte after `getSet`.
@MainActor
final class SonySession {
    private let transport: PTPTransport
    private(set) var properties: [UInt16: PTPPropertyDescriptor] = [:]
    private var connectedAt = ContinuousClock.now

    init(transport: PTPTransport) {
        self.transport = transport
    }

    /// The camera refuses everything else until this sequence is complete.
    func connect() async throws {
        _ = try? await transport.send(
            PTPOperation.openSession, parameters: [1], throwOnError: false)
        try await transport.send(PTPOperation.sonySDIOConnect, parameters: [1, 0, 0])
        try await transport.send(PTPOperation.sonySDIOConnect, parameters: [2, 0, 0])
        // 200 is the version that current Alpha bodies speak.
        let info = try await transport.send(
            PTPOperation.sonyGetSDIOExtDeviceInfo, parameters: [0x00C8])
        guard !info.data.isEmpty else {
            throw PTPError.handshakeFailed("the camera said nothing about itself")
        }
        try await transport.send(PTPOperation.sonySDIOConnect, parameters: [3, 0, 0])
        try await refreshProperties()
        connectedAt = .now
    }

    // MARK: - Properties

    private func refreshProperties() async throws {
        let response = try await transport.send(PTPOperation.sonyGetAllDevicePropData)
        guard !response.data.isEmpty else { return }
        let parsed = try Self.parseProperties(response.data)
        if !parsed.isEmpty { properties = parsed }
    }

    /// What can be read of the camera's property table: a property it doesn't
    /// understand ends it, as there's no telling where the next one starts.
    nonisolated static func parseProperties(
        _ data: Data
    ) throws -> [UInt16: PTPPropertyDescriptor] {
        var reader = PTPReader(data)
        let count = try reader.u32()
        _ = try reader.u32()
        var parsed: [UInt16: PTPPropertyDescriptor] = [:]
        for _ in 0..<count {
            guard let property = try? parseDescriptor(&reader) else { break }
            parsed[property.code] = property
        }
        return parsed
    }

    private nonisolated static func parseDescriptor(
        _ reader: inout PTPReader
    ) throws -> PTPPropertyDescriptor {
        let code = try reader.u16()
        let type = try reader.u16()
        let getSet = try reader.u8()
        let enabled = try reader.u8()
        let defaultValue = try reader.value(ofType: type)
        let currentValue = try reader.value(ofType: type)
        var form = PTPPropertyDescriptor.Form.none
        switch try reader.u8() {
        case 1:
            form = .range(
                min: try reader.value(ofType: type), max: try reader.value(ofType: type),
                step: try reader.value(ofType: type))
        case 2:
            let count = try reader.u16()
            form = .enumeration(try (0..<count).map { _ in try reader.value(ofType: type) })
        default:
            break
        }
        return PTPPropertyDescriptor(
            code: code, dataType: type, writable: getSet != 0, enabled: enabled != 0,
            defaultValue: defaultValue, currentValue: currentValue, form: form)
    }

    private func value(of property: UInt16) -> UInt64? {
        properties[property]?.currentValue.rawBits
    }

    // MARK: - Live view

    func liveViewJPEG() async throws -> Data {
        let response = try await transport.send(
            PTPOperation.getObject, parameters: [SonyObject.liveView], throwOnError: false)
        guard response.isOK, let jpeg = Self.jpeg(in: response.data) else {
            throw PTPError.noLiveView
        }
        return jpeg
    }

    /// The JPEG inside a live-view frame. The header before it varies from one
    /// camera to another, so it's found by its own markers.
    nonisolated static func jpeg(in data: Data) -> Data? {
        guard let start = data.firstRange(of: Data([0xFF, 0xD8])),
            let end = data.lastRange(of: Data([0xFF, 0xD9])),
            end.lowerBound > start.lowerBound
        else { return nil }
        return data.subdata(in: start.lowerBound..<end.upperBound)
    }

    // MARK: - Taking a picture

    func takePicture() async throws -> Data {
        // Some bodies, the α7C among them, ignore the shutter for their first
        // three seconds.
        try await Task.sleep(until: connectedAt.advanced(by: .seconds(3)))
        try await sendPicturesHere()
        // One left over from before would be taken for this one.
        _ = try await fetchPictures(orIfNoneCounted: false)

        try await press(SonyProperty.shutterHalfway, true)
        do {
            try await press(SonyProperty.shutter, true)
            try await waitForFocus()
        } catch {
            try? await letGo()
            throw error
        }
        try await letGo()

        // The property also turns 1 before the picture is ready, and asking
        // for it then crashes the camera.
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            let pictures = try await fetchPictures(orIfNoneCounted: true)
            // With RAW + JPEG there are two; the JPEG has the lens's own
            // distortion taken out.
            if let jpeg = pictures.first(where: { $0.starts(with: [0xFF, 0xD8]) }) { return jpeg }
            if let picture = pictures.first { return picture }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw PTPError.noPicture
    }

    /// A camera set to keep its pictures on the card would never send one.
    private func sendPicturesHere() async throws {
        try await refreshProperties()
        guard let destination = properties[SonyProperty.stillImageDestination],
            destination.currentValue.rawBits == 1, destination.writable
        else { return }
        _ = try? await transport.send(
            PTPOperation.sonySetControlDeviceA,
            parameters: [UInt32(SonyProperty.stillImageDestination)],
            outData: PTPValue.u16(17).encoded(as: destination.dataType))
    }

    private func press(_ button: UInt16, _ isDown: Bool) async throws {
        try await transport.send(
            PTPOperation.sonySetControlDeviceB, parameters: [UInt32(button)],
            outData: PTPValue.u16(isDown ? 2 : 1).encoded(as: PTPDataType.uint16))
    }

    private func letGo() async throws {
        try await press(SonyProperty.shutter, false)
        try await press(SonyProperty.shutterHalfway, false)
    }

    private func waitForFocus() async throws {
        guard value(of: SonyProperty.focusMode) != 1 else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < deadline {
            try await refreshProperties()
            if let focus = value(of: SonyProperty.focusFound), focus == 2 || focus == 3 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Every picture waiting in the camera's memory.
    ///
    /// The property's low bits count them. libgphoto2 also takes a count of
    /// none for ready, so just after a picture that's tried too, and a refusal
    /// taken to mean not yet.
    private func fetchPictures(orIfNoneCounted triesAnyway: Bool) async throws -> [Data] {
        var pictures: [Data] = []
        while pictures.count < 6 {
            try await refreshProperties()
            guard let waiting = value(of: SonyProperty.objectInMemory), waiting >= 0x8000,
                waiting > 0x8000 || (triesAnyway && pictures.isEmpty)
            else { break }
            let info = try await transport.send(
                PTPOperation.getObjectInfo, parameters: [SonyObject.picture], throwOnError: false)
            guard info.isOK else { break }
            let picture = try await transport.send(
                PTPOperation.getObject, parameters: [SonyObject.picture])
            pictures.append(picture.data)
        }
        return pictures
    }
}
