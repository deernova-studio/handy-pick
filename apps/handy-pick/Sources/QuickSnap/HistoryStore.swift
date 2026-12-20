import Foundation
import QuickSnapCore

/// Only a local opt-in creates this file. The file itself also records the opt-in,
/// so an interrupted mode switch cannot leave a second, contradictory setting.
@MainActor final class HistoryStore {
    private struct Archive: Codable {
        let version: Int
        let entries: [ClipboardHistory.Entry]
    }

    private let writer = DispatchQueue(label: "HandyPick.history", qos: .utility)
    private var pending: DispatchWorkItem?
    private var file: URL?
    var isEnabled: Bool { file != nil }
    var reportError: ((String) -> Void)?

    private func location() throws -> URL {
        guard let identifier = Bundle.main.bundleIdentifier else { throw CocoaError(.fileReadUnknown) }
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: false)
        return root.appendingPathComponent(identifier, isDirectory: true).appendingPathComponent("History.plist")
    }

    func load() throws -> [ClipboardHistory.Entry] {
        let url = try location()
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let archive = try PropertyListDecoder().decode(Archive.self, from: data)
        guard archive.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        file = url
        return archive.entries
    }

    func setEnabled(_ enabled: Bool, entries: [ClipboardHistory.Entry]) throws {
        guard enabled != isEnabled else { return }
        if enabled {
            let url = try location()
            var directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var options = URLResourceValues()
            options.isExcludedFromBackup = true
            try directory.setResourceValues(options)
            try Self.write(entries, to: url)
            file = url
        } else if let url = file {
            // Drain the serial writer before removing the opted-in copy. No
            // delayed clipboard update may recreate it in memory-only mode.
            finish()
            try FileManager.default.removeItem(at: url)
            file = nil
        }
    }

    func save(_ entries: [ClipboardHistory.Entry]) {
        guard let url = file else { return }
        pending?.cancel()
        let operation = DispatchWorkItem { [weak self] in
            do {
                try Self.write(entries, to: url)
            } catch {
                let message = L10n.format("status.historySave", error.localizedDescription)
                DispatchQueue.main.async {
                    guard let self, self.isEnabled else { return }
                    self.reportError?(message)
                }
            }
        }
        pending = operation
        writer.async(execute: operation)
    }

    func finish() {
        writer.sync {}
        pending = nil
    }

    private nonisolated static func write(_ entries: [ClipboardHistory.Entry], to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Archive(version: 1, entries: entries))
        try data.write(to: url, options: .atomic)
    }
}
