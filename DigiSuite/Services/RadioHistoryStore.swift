import Foundation
import Combine

@MainActor
final class RadioHistoryStore: ObservableObject {
    @Published private(set) var items: [RadioHistoryItem] = []

    private struct StoredEntry: Codable {
        var kind: String
        var id: UUID
        var mode: RadioModeID
        var date: Date
        var width: Int?
        var height: Int?
        var complete: Bool?
        var offsetHz: Int?
        var imageFile: String?
        var message: String?
        var frequencyHz: Int?
        var snr: Int?
        var myCallsign: String?
        var dxCallsign: String?
        var dxGrid: String?
        var report: String?
        var startedAt: Date?
        var myGrid: String?
        var dxReport: String?
        var sourceID: UUID?
    }

    private let directory: URL
    private let indexURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let persistQueue = DispatchQueue(label: "radio.history.persist", qos: .utility)
    private var persistScheduled = false

    init(fileManager: FileManager = .default) {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let historyDirectory = base.appendingPathComponent("RadioHistory", isDirectory: true)
        directory = historyDirectory
        indexURL = historyDirectory.appendingPathComponent("history.json")
        try? fileManager.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL), let decoded = try? decoder.decode([StoredEntry].self, from: data) {
            items = decoded.compactMap { entry in
                if entry.kind == "picture", let file = entry.imageFile,
                   let rgba = try? Data(contentsOf: historyDirectory.appendingPathComponent(file)) {
                    return .picture(RadioPicture(id: entry.id, mode: entry.mode, startedAt: entry.date,
                                                 width: entry.width ?? 320, height: entry.height ?? 240,
                                                 rgba: rgba, complete: entry.complete ?? false,
                                                 frequencyOffsetHz: entry.offsetHz ?? 0))
                }
                if entry.kind == "qso", let dx = entry.dxCallsign {
                    return .qso(QSORecord(id: entry.id, mode: entry.mode,
                                          startedAt: entry.startedAt, completedAt: entry.date,
                                          myCallsign: entry.myCallsign ?? "", myGrid: entry.myGrid,
                                          dxCallsign: dx, dxGrid: entry.dxGrid, report: entry.report,
                                          dxReport: entry.dxReport, sourceID: entry.sourceID))
                }
                // Legacy decoded/sent text entries are dropped: history keeps only
                // completed SSTV pictures and completed QSOs.
                return nil
            }.sorted { $0.date > $1.date }
        }
    }

    func add(_ item: RadioHistoryItem) {
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        if case .picture(let picture) = item {
            try? picture.rgba.write(to: pictureURL(for: picture), options: .atomic)
        }
        schedulePersist()
    }

    func delete(_ item: RadioHistoryItem) {
        items.removeAll { $0.id == item.id }
        if case .picture(let picture) = item { try? FileManager.default.removeItem(at: pictureURL(for: picture)) }
        schedulePersist()
    }

    func pictureURL(for picture: RadioPicture) -> URL {
        directory.appendingPathComponent("\(picture.id.uuidString).rgba")
    }

    /// Decodes arrive in bursts (several per FT8 slot). Re-encoding the whole index
    /// and writing it to disk on each one, on the main thread, grows with the
    /// history size and stalled the UI every time a station was decoded. Coalesce
    /// writes: at most one snapshot every 2 s, encoded and written off the main
    /// thread.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        persistQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let snapshot: [StoredEntry] = DispatchQueue.main.sync {
                self.persistScheduled = false
                return self.items.map(Self.storedEntry(for:))
            }
            self.write(snapshot)
        }
    }

    nonisolated private func write(_ entries: [StoredEntry]) {
        do {
            let data = try encoder.encode(entries)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            NSLog("Could not save modem history: %@", error.localizedDescription)
        }
    }

    private static func storedEntry(for item: RadioHistoryItem) -> StoredEntry {
        switch item {
        case .picture(let picture):
            return StoredEntry(kind: "picture", id: picture.id, mode: picture.mode, date: picture.startedAt,
                               width: picture.width, height: picture.height, complete: picture.complete,
                               offsetHz: picture.frequencyOffsetHz, imageFile: "\(picture.id.uuidString).rgba",
                               message: nil, frequencyHz: nil, snr: nil,
                               myCallsign: nil, dxCallsign: nil, dxGrid: nil, report: nil,
                               startedAt: nil, myGrid: nil, dxReport: nil, sourceID: nil)
        case .qso(let qso):
            return StoredEntry(kind: "qso", id: qso.id, mode: qso.mode, date: qso.completedAt,
                               width: nil, height: nil, complete: nil, offsetHz: nil, imageFile: nil,
                               message: nil, frequencyHz: nil, snr: nil,
                               myCallsign: qso.myCallsign, dxCallsign: qso.dxCallsign,
                               dxGrid: qso.dxGrid, report: qso.report,
                               startedAt: qso.startedAt, myGrid: qso.myGrid,
                               dxReport: qso.dxReport, sourceID: qso.sourceID)
        }
    }
}
