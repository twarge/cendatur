import CoreGraphics
import Foundation

/// Something that can look down at a book: a webcam, or a Sony camera on USB.
@MainActor
protocol BookCamera: AnyObject {
    /// What it sees, a few times a second. Called off the main actor.
    var onFrame: (@Sendable (CGImage) -> Void)? { get set }
    /// Something is wrong, or, with nil, no longer is.
    var onProblem: ((String?) -> Void)? { get set }

    func start() async throws
    func stop() async
    /// The best picture it can take, as a file.
    func takePhoto() async throws -> Data
}

nonisolated struct CameraError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
