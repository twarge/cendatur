import Foundation
import Observation

nonisolated struct ScanDocument: Identifiable, Equatable, Hashable {
    let url: URL
    let name: String
    let modified: Date
    /// In iCloud Drive but not on this device yet.
    let isInCloudOnly: Bool

    var id: URL { url }
}

/// The scans to show: every PDF in Cendatur's iCloud Drive folder, the Mac's
/// included, and in its folder on this device.
///
/// It has the parts of the Mac's `ScanLibrary` that the engine calls. That one
/// keeps a list of its own because a Mac's scans are saved, and moved, to
/// anywhere; here the folders are the list.
@MainActor
@Observable
final class ScanLibrary {
    static let shared = ScanLibrary()

    private(set) var documents: [ScanDocument] = []

    @ObservationIgnored private var query: NSMetadataQuery?

    init() {
        refresh()
    }

    func refresh() {
        watchCloud()
        let documents = (onDevice() + inCloud()).sorted { $0.modified > $1.modified }
        if documents != self.documents { self.documents = documents }
    }

    func noteSaved(id: UUID, url: URL) {
        refresh()
    }

    func delete(_ document: ScanDocument) throws {
        do {
            try FileManager.default.trashItem(at: document.url, resultingItemURL: nil)
        } catch {
            // Files on the device have no trash to go to.
            try FileManager.default.removeItem(at: document.url)
        }
        refresh()
    }

    /// Fetches the scan if it's only in iCloud; false when it doesn't come.
    func makeAvailable(_ document: ScanDocument) async -> Bool {
        guard document.isInCloudOnly else { return true }
        try? FileManager.default.startDownloadingUbiquitousItem(at: document.url)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            var url = document.url
            url.removeAllCachedResourceValues()
            let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                .ubiquitousItemDownloadingStatus
            if status == .current || status == .downloaded { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    // MARK: - The two folders

    private func onDevice() -> [ScanDocument] {
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: .documentsDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.pathExtension.lowercased() == "pdf" }.map { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return ScanDocument(
                url: url, name: url.deletingPathExtension().lastPathComponent,
                modified: values?.contentModificationDate ?? .distantPast, isInCloudOnly: false)
        }
    }

    /// Asked of iCloud rather than read from the folder, which only shows
    /// what has already been downloaded.
    private func inCloud() -> [ScanDocument] {
        guard let query else { return [] }
        query.disableUpdates()
        defer { query.enableUpdates() }
        return (0..<query.resultCount).compactMap { index in
            guard let item = query.result(at: index) as? NSMetadataItem,
                let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL
            else { return nil }
            let status =
                item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            return ScanDocument(
                url: url, name: url.deletingPathExtension().lastPathComponent,
                modified: item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date
                    ?? .distantPast,
                isInCloudOnly: status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded)
        }
    }

    private func watchCloud() {
        guard ICloudFolder.shared.url != nil else {
            query?.stop()
            query = nil
            return
        }
        guard query == nil else { return }
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(format: "%K LIKE[c] '*.pdf'", NSMetadataItemFSNameKey)
        for name in [
            Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate,
        ] {
            NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) {
                _ in
                Task { @MainActor in ScanLibrary.shared.refresh() }
            }
        }
        self.query = query
        query.start()
    }
}
