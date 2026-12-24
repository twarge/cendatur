import CoreGraphics
import Foundation

extension ScannerEngine {
    /// Adds photos of a book to the open document, or a new one, flattening
    /// each into its page or two. They show at once and are worked on behind;
    /// the PDF is written when the last is done.
    ///
    /// - Parameter isLastBatch: false while the camera window is open, as more
    ///   are to come. `finishPhotos` ends the batch then.
    func addPhotos(_ sources: [BookPhoto.Source], isLastBatch: Bool = true) async {
        guard !isBusy, !sources.isEmpty else { return }
        lastError = nil
        feederWasEmpty = false
        let document = openDocument()
        document.needsFinalSave = true
        // Held until all are in, so the first to finish doesn't save alone.
        document.processingRemaining += 1
        var unreadable = 0
        for source in sources {
            let thumbnail = await Task.detached(priority: .userInitiated) {
                BookPhoto.thumbnail(of: source)
            }.value
            guard let thumbnail else {
                unreadable += 1
                continue
            }
            var page = ScannedPage(image: thumbnail, dpi: 72)
            page.isProcessing = true
            document.pages.append(page)
            flatten(source, for: page.id, in: document)
        }
        if unreadable > 0 {
            lastError =
                unreadable == 1
                ? "One photo couldn't be opened." : "\(unreadable) photos couldn't be opened."
        }
        document.processingRemaining -= 1
        if document.pages.isEmpty {
            if current === document { current = nil }
            return
        }
        if isLastBatch { finishPhotos() }
        await photosDrained(for: document)
    }

    /// No more photos for now: the next scan starts a PDF of its own, unless
    /// scans are being combined.
    func finishPhotos() {
        if !settings.appendScans { current?.isOpen = false }
    }

    private func flatten(
        _ source: BookPhoto.Source, for pageID: UUID, in document: ActiveDocument
    ) {
        document.processingRemaining += 1
        let settings = settings
        Task {
            await PageQueue.photos.enter()
            let outcome = await Task.detached(priority: .utility) { () -> BookPhoto.Outcome? in
                guard let photo = BookPhoto(source) else { return nil }
                return await photo.pages(settings: settings)
            }.value
            await PageQueue.photos.leave()

            // The page may have been deleted meanwhile.
            if let index = document.pages.firstIndex(where: { $0.id == pageID }) {
                document.pages.replaceSubrange(index...index, with: outcome?.pages ?? [])
                if outcome == nil {
                    lastError = "One photo couldn't be opened."
                } else if outcome?.isFlattened == false {
                    lastError = "No staves found on page \(index + 1), so it's as photographed."
                }
            }
            document.processingRemaining -= 1
            await photosDrained(for: document)
        }
    }

    private func photosDrained(for document: ActiveDocument) async {
        // One discarded while its photos were being flattened mustn't be
        // written again.
        guard current === document || document.isRetired else { return }
        await processingDrained(for: document)
        guard document.processingRemaining == 0, current === document else { return }
        await suggestName(for: document)
    }
}
