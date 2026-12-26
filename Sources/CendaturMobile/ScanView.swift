import QuickLook
import SwiftUI

/// The scan in progress: its pages as they arrive, and what can be done with
/// them until it's finished.
struct ScanView: View {
    @Environment(ScannerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var name = ""
    @FocusState private var isNaming: Bool
    @State private var deletion: ScannerEngine.PageDeletion?
    @State private var isConfirmingDiscard = false
    @State private var previewed: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: isRoomy ? 240 : 140), spacing: 16)],
                    spacing: 16
                ) {
                    ForEach(Array(engine.pages.enumerated()), id: \.element.id) { index, page in
                        PageCell(page: page, number: index + 1, maxPixels: isRoomy ? 1000 : 600)
                            .contextMenu { menu(for: page) }
                    }
                }
            }
            .padding()
        }
        .overlay {
            if engine.pages.isEmpty {
                if engine.isBusy {
                    ProgressView(engine.status == .detecting ? "Looking for the scanner…" : "Scanning…")
                } else {
                    ContentUnavailableView {
                        Label("Nothing Scanned", systemImage: "scanner")
                    } description: {
                        Text(message ?? "Load paper into the scanner and tap Scan.")
                    }
                }
            }
        }
        .navigationTitle("Scan")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis.circle") {
                    if let url = engine.documentURL, !isUnsettled {
                        Button("Preview", systemImage: "eye") { previewed = url }
                        ShareLink(item: url)
                    }
                    Button("Discard Scan", systemImage: "trash", role: .destructive) {
                        isConfirmingDiscard = true
                    }
                }
                .disabled(engine.isBusy || engine.pages.isEmpty)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    commitName()
                    engine.done()
                    dismiss()
                }
                .disabled(engine.isBusy || engine.pages.isEmpty)
            }
        }
        .safeAreaInset(edge: .bottom) {
            ScanButton { Task { await engine.scan() } }
                .padding()
        }
        .quickLookPreview($previewed)
        .confirmationDialog(
            "Discard this scan?", isPresented: $isConfirmingDiscard, titleVisibility: .visible
        ) {
            Button("Discard \(pageCount(engine.pages.count))", role: .destructive) {
                engine.discardCurrent()
                dismiss()
            }
        } message: {
            Text("Its pages and its PDF are deleted.")
        }
        .onChange(of: engine.documentDisplayName, initial: true) { _, new in
            // A suggested name mustn't replace one being typed.
            if !isNaming { name = new }
        }
        .onChange(of: isNaming) { _, isNaming in
            if !isNaming { commitName() }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: engine.pages.count)
    }

    /// An iPad's screen, or most of it, has room for pages large enough to
    /// read. A large iPhone on its side is wide too, but not tall enough.
    private var isRoomy: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    /// The file is about to be written again.
    private var isUnsettled: Bool {
        engine.isSaving || (engine.current?.processingRemaining ?? 0) > 0
    }

    private var message: String? {
        engine.lastError ?? (engine.feederWasEmpty ? "There's no paper in the scanner." : nil)
    }

    @ViewBuilder private var header: some View {
        if !engine.pages.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Name", text: $name)
                    .font(.title3.weight(.semibold))
                    .focused($isNaming)
                    .submitLabel(.done)
                HStack(spacing: 6) {
                    if let activity = engine.activity {
                        ProgressView().controlSize(.small)
                        Text(activity)
                    } else {
                        Text("\(pageCount(engine.pages.count)), \(engine.destinationDisplay)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let message {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if let deletion {
                    HStack {
                        Text("Page deleted")
                        Button("Undo") {
                            engine.restore(deletion)
                            self.deletion = nil
                        }
                    }
                    .font(.subheadline)
                }
                if let skipped = engine.current?.skippedBlankPages.count, skipped > 0 {
                    HStack {
                        Text(skipped == 1 ? "1 blank page skipped" : "\(skipped) blank pages skipped")
                        Button("Put Back") { engine.restoreSkippedBlankPages() }
                            .disabled(engine.isBusy)
                    }
                    .font(.subheadline)
                }
            }
        }
    }

    @ViewBuilder private func menu(for page: ScannedPage) -> some View {
        Button("Rotate Left", systemImage: "rotate.left") {
            engine.rotatePages(withIDs: [page.id], clockwise: false)
        }
        .disabled(engine.isBusy || page.isProcessing)
        Button("Rotate Right", systemImage: "rotate.right") {
            engine.rotatePages(withIDs: [page.id], clockwise: true)
        }
        .disabled(engine.isBusy || page.isProcessing)
        Button("Delete Page", systemImage: "trash", role: .destructive) {
            deletion = engine.deletePages(withIDs: [page.id])
        }
        .disabled(engine.isBusy)
    }

    private func commitName() {
        guard engine.current != nil, name != engine.documentDisplayName else { return }
        engine.renameDocument(to: name)
        name = engine.documentDisplayName
    }
}

/// One page, drawn small: a grid of whole pages would have every one of them
/// decoded at full size.
private struct PageCell: View {
    let page: ScannedPage
    let number: Int
    /// The thumbnail's longer side.
    let maxPixels: CGFloat
    @State private var thumbnail: CGImage?

    private struct Source: Equatable {
        let image: ObjectIdentifier
        let maxPixels: CGFloat
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else {
                    Rectangle().fill(.quaternary)
                        .aspectRatio(
                            CGFloat(page.image.width) / CGFloat(max(1, page.image.height)),
                            contentMode: .fit)
                }
                if page.isProcessing { ProgressView() }
            }
            .clipShape(.rect(cornerRadius: 4))
            .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            Text("\(number)").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(number)")
        .task(id: Source(image: ObjectIdentifier(page.image), maxPixels: maxPixels)) {
            let (image, maxPixels) = (page.image, maxPixels)
            thumbnail = await Task.detached(priority: .userInitiated) {
                Self.small(image, maxPixels: maxPixels)
            }.value
        }
    }

    nonisolated private static func small(_ image: CGImage, maxPixels: CGFloat) -> CGImage? {
        let scale = min(1, maxPixels / CGFloat(max(image.width, image.height)))
        let size = CGSize(
            width: (CGFloat(image.width) * scale).rounded(.up),
            height: (CGFloat(image.height) * scale).rounded(.up))
        guard
            let context = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage()
    }
}
