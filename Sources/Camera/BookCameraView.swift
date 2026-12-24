import SwiftUI

/// Photographs a book a page or a spread at a time, by hand or whenever a page
/// is turned. The pages appear in the open document as they're taken.
struct BookCameraView: View {
    static let windowID = "camera"

    @Environment(ScannerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @State private var capture = BookCapture(engine: .shared)

    var body: some View {
        VStack(spacing: 0) {
            preview
            controls
        }
        .onAppear { capture.open() }
        .onDisappear { Task { await capture.close() } }
        .sensoryFeedback(.impact, trigger: capture.photoCount)
    }

    private var preview: some View {
        ZStack {
            Color.black
            if let frame = capture.frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFit()
            } else if capture.isStarting {
                ProgressView("Starting the camera…")
                    .controlSize(.large)
                    .environment(\.colorScheme, .dark)
            } else if capture.choices.isEmpty {
                ContentUnavailableView(
                    "No Camera", systemImage: "camera",
                    description: Text(
                        "Connect a webcam, or a Sony camera set to PC Remote. "
                            + "Look down on the book from straight above, on something dark.")
                )
                .foregroundStyle(.white)
            }
            if capture.isTakingPhoto {
                ProgressView("Taking the picture…")
                    .padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 10))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Camera preview")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem = capture.problem ?? engine.lastError {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { options }
                VStack(alignment: .leading) { options }
            }
            HStack {
                Text(status).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                #if os(iOS)
                Button("Done") { dismiss() }
                #endif
                Button {
                    Task { await capture.takePhoto() }
                } label: {
                    Label("Take Photo", systemImage: "camera.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!capture.canTakePhoto)
            }
            .controlSize(.large)
        }
        .padding()
        .background(.bar)
    }

    @ViewBuilder private var options: some View {
        @Bindable var capture = capture
        @Bindable var engine = engine
        Picker("Camera", selection: $capture.selectedID) {
            ForEach(capture.choices) { Text($0.name).tag(Optional($0.id)) }
        }
        .disabled(capture.isTakingPhoto || capture.choices.isEmpty)
        Picker("Page Size", selection: $engine.settings.bookPaper) {
            ForEach(BookPaper.allCases) { Text($0.label).tag($0) }
        }
        .help("The size of the book's pages, which a photo can't tell")
        Toggle("Take one at each page turn", isOn: $capture.isAutomatic)
            .help("Takes a picture whenever the book has changed and come to rest")
    }

    private var status: String {
        if let activity = engine.activity { return activity }
        let count = engine.pages.count
        return count == 1 ? "1 page" : "\(count) pages"
    }
}
