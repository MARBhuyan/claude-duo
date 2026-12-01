import Foundation
import CryptoKit
import Darwin

// Claude processes memory imports asynchronously. This path only submits additions
// and updates through its import endpoint; it never calls delete, reset or edit.
// Imported text may be rewritten or omitted by Claude, so this is not an exact clone.

struct MemoryEntry: Codable, Equatable, Sendable {
    let path: String
    let content: String
    let digest: String
    init(path: String, content: String) throws {
        guard !path.isEmpty, path.utf8.count <= 512,
              !path.split(separator: "/").contains(".."), content.utf8.count <= 128_000 else {
            throw SettingsSyncError("Claude returned an unsupported memory entry. Nothing was imported.")
        }
        self.path = path
        self.content = content
        self.digest = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct MemorySnapshot: Codable {
    let entries: [MemoryEntry]
    let paths: Set<String>
    static func load(_ api: SettingsSyncTransport) async throws -> MemorySnapshot {
        let list = try await api.json("POST", "/api/organizations/\(api.org)/melange/list", value: .object([:]))
        guard let rows = list["data"].array, rows.count <= 1000 else {
            throw SettingsSyncError("Claude changed its memory-list format; memory sync stopped.")
        }
        var entries: [MemoryEntry] = []
        var paths = Set<String>()
        for row in rows {
            guard let path = row["path"].string else { throw SettingsSyncError("A memory entry had no path.") }
            // Projects have separate identities across accounts. Never place their
            // memories into the destination's general account memory.
            if row["project_uuid"].string != nil || path.drop(while: { $0 == "/" }).hasPrefix("projects/") { continue }
            guard paths.insert(path).inserted else { throw SettingsSyncError("Claude returned duplicate memory paths.") }
        }
        let orderedPaths = paths.sorted()
        for start in stride(from: 0, to: orderedPaths.count, by: 6) {
            let chunk = Array(orderedPaths[start..<min(start + 6, orderedPaths.count)])
            let loaded = try await withThrowingTaskGroup(of: MemoryEntry.self) { group in
                for path in chunk {
                    group.addTask {
                        let read = try await api.json("POST", "/api/organizations/\(api.org)/melange/read", value: .object(["path": .string(path)]))
                        guard let content = read["content"].string, read["path"].string == path else {
                            throw SettingsSyncError("A memory entry changed while reading it. Preview again.")
                        }
                        return try MemoryEntry(path: path, content: content)
                    }
                }
                var result: [MemoryEntry] = []
                for try await entry in group { result.append(entry) }
                return result
            }
            entries += loaded
        }
        return MemorySnapshot(entries: entries.sorted { $0.path < $1.path }, paths: paths)
    }
}

struct MemorySyncPlan {
    let source: MemorySnapshot
    let destination: MemorySnapshot
    let candidates: [MemoryEntry]
    let baseline: [String: String]
    let batch: [MemoryEntry]
    var summary: String { "\(candidates.count) new or changed memory topics; \(batch.count) ready for this import" }
    var fingerprint: String {
        (source.entries.map { $0.path + ":" + $0.digest } + destination.entries.map { "to:" + $0.path + ":" + $0.digest } + candidates.map { "send:" + $0.path }).joined(separator: "\n")
    }
    static func build(sourceAPI: SettingsSyncTransport, targetAPI: SettingsSyncTransport,
                      baseline: [String: String]) async throws -> MemorySyncPlan {
        async let sourceRead = MemorySnapshot.load(sourceAPI)
        async let targetRead = MemorySnapshot.load(targetAPI)
        let (source, target) = try await (sourceRead, targetRead)
        let changed = source.entries.filter { entry in
            if let old = baseline[entry.path] { return old != entry.digest }
            return !target.paths.contains(entry.path)
        }
        var batch: [MemoryEntry] = []
        for entry in changed {
            let next = batch + [entry]
            if importText(next).utf8.count > 20_000 { break }
            batch = next
        }
        if !changed.isEmpty && batch.isEmpty {
            throw SettingsSyncError("A memory topic exceeds Claude's import size. No memory was imported.")
        }
        return MemorySyncPlan(source: source, destination: target, candidates: changed, baseline: baseline, batch: batch)
    }
    static func importText(_ entries: [MemoryEntry]) -> String {
        entries.map { "## \($0.path)\n\($0.content)" }.joined(separator: "\n\n")
    }
    func nextBaseline() -> [String: String] {
        var next = baseline
        let submitted = Set(batch.map(\.path))
        for entry in source.entries where destination.paths.contains(entry.path) && !submitted.contains(entry.path) {
            next[entry.path] = entry.digest
        }
        return next
    }
}

struct MemoryPendingImport: Codable {
    var id = UUID()
    var date = Date()
    var status: String
    let backupPath: String
    let submittedHashes: [String: String]
    let observedBaseline: [String: String]
    var topicCount: Int { submittedHashes.count }
}

private final class MemoryImportLease {
    private let descriptor: Int32
    init(file: URL) throws {
        descriptor = Darwin.open(file.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw SettingsSyncError("Could not protect this memory import request.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); throw SettingsSyncError("Another memory import is already being prepared for these accounts.")
        }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

struct MemorySyncResult {
    let folder: URL?
    let message: String
    let baseline: [String: String]
    static func apply(_ plan: MemorySyncPlan, sourceAPI: SettingsSyncTransport, targetAPI: SettingsSyncTransport,
                      backupRoot: URL, pendingURL: URL? = nil) async throws -> MemorySyncResult {
        let direction = SHA256.hash(data: Data((sourceAPI.org + "->" + targetAPI.org).utf8)).map { String(format: "%02x", $0) }.joined()
        let receiptURL = pendingURL ?? backupRoot.appendingPathComponent("pending-" + direction + ".json")
        try FileManager.default.createDirectory(at: receiptURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lease = try MemoryImportLease(file: receiptURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(lease) {} }
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            throw SettingsSyncError("A previous memory request still needs review. Check its status and the destination memory before submitting another import.")
        }
        async let sourceRead = MemorySnapshot.load(sourceAPI)
        async let targetRead = MemorySnapshot.load(targetAPI)
        let (freshSource, freshTarget) = try await (sourceRead, targetRead)
        guard freshSource.entries == plan.source.entries, freshTarget.entries == plan.destination.entries else {
            throw SettingsSyncError("Memory changed after Preview. Preview again before importing.")
        }
        let next = plan.nextBaseline()
        guard !plan.batch.isEmpty else {
            return MemorySyncResult(folder: nil, message: "No new memory topics to import.", baseline: next)
        }
        let folder = backupRoot.appendingPathComponent("memory-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupRoot.path)
        try privateSave(plan.source, to: folder.appendingPathComponent("source-before.json"))
        try privateSave(plan.destination, to: folder.appendingPathComponent("destination-before.json"))
        let text = MemorySyncPlan.importText(plan.batch)
        try privateText(text, to: folder.appendingPathComponent("submitted-memory.txt"))
        try Task.checkCancellation()
        var receipt = MemoryPendingImport(status: "submitting", backupPath: folder.path,
            submittedHashes: Dictionary(uniqueKeysWithValues: plan.batch.map { ($0.path, $0.digest) }), observedBaseline: next)
        try FileManager.default.createDirectory(at: receiptURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try privateSave(receipt, to: receiptURL)
        do {
            let response = try await targetAPI.json("POST", "/api/organizations/\(targetAPI.org)/melange/import_external",
                                                    value: .object(["raw_export": .string(text)]))
            guard let status = response["status"].string, ["pending", "ok"].contains(status) else {
                // The response cannot prove incorporation. Keep the request for manual review.
                receipt.status = "unknown"
                try privateSave(receipt, to: receiptURL)
                throw SettingsSyncError("Claude returned an unrecognized import acknowledgement. Check the destination before retrying.")
            }
            receipt.status = status
            try privateSave(receipt, to: receiptURL)
            try privateSave(receipt, to: folder.appendingPathComponent("import-receipt.json"))
            let result = "Submitted \(plan.batch.count) memory topics (\(status)); not verified as incorporated. Check Claude’s memory, then mark this request reviewed. \(plan.candidates.count - plan.batch.count) topics remain for a later run."
            try privateText(result, to: folder.appendingPathComponent("report.txt"))
            return MemorySyncResult(folder: folder, message: result, baseline: next)
        } catch {
            if let http = error as? SyncHTTPError, [400, 401, 403, 404, 413, 422, 429].contains(http.status) {
                receipt.status = "rejected"
            } else if receipt.status == "submitting" { receipt.status = "unknown" }
            try? privateSave(receipt, to: receiptURL)
            try? privateSave(receipt, to: folder.appendingPathComponent("import-receipt.json"))
            try? privateText("Import did not complete: " + error.localizedDescription, to: folder.appendingPathComponent("report.txt"))
            throw SyncRunFailure(message: "Memory import needs attention. No submitted topic was marked incorporated. " + error.localizedDescription, folder: folder)
        }
    }
    private static func privateText(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func privateSave<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

enum MemorySyncHistory {
    static func url(root: URL, source: UUID, target: UUID) -> URL {
        root.appendingPathComponent("settings-sync-memory-history")
            .appendingPathComponent("\(source.uuidString)-\(target.uuidString).json")
    }
    static func pendingURL(root: URL, source: UUID, target: UUID) -> URL {
        root.appendingPathComponent("settings-sync-memory-pending")
            .appendingPathComponent("\(source.uuidString)-\(target.uuidString).json")
    }
    static func hasPending(root: URL, source: UUID, target: UUID) -> Bool {
        FileManager.default.fileExists(atPath: pendingURL(root: root, source: source, target: target).path)
    }
    static func pending(root: URL, source: UUID, target: UUID) throws -> MemoryPendingImport? {
        let file = pendingURL(root: root, source: source, target: target)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(MemoryPendingImport.self, from: Data(contentsOf: file))
    }
    static func resolvePending(root: URL, source: UUID, target: UUID, reviewed: Bool) throws {
        let file = pendingURL(root: root, source: source, target: target)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let lease = try MemoryImportLease(file: file.appendingPathExtension("lock"))
        defer { withExtendedLifetime(lease) {} }
        if reviewed {
            guard let receipt = try pending(root: root, source: source, target: target) else { return }
            guard receipt.status != "rejected" else { throw SettingsSyncError("A rejected request cannot be marked reviewed as an import. Clear the failed attempt, correct it, and preview again.") }
            var baseline = receipt.observedBaseline
            for (path, hash) in receipt.submittedHashes { baseline[path] = hash }
            try save(baseline, root: root, source: source, target: target)
        }
        try FileManager.default.removeItem(at: pendingURL(root: root, source: source, target: target))
    }
    static func load(root: URL, source: UUID, target: UUID) -> [String: String] {
        let file = url(root: root, source: source, target: target)
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
    static func save(_ baseline: [String: String], root: URL, source: UUID, target: UUID) throws {
        let file = url(root: root, source: source, target: target)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.deletingLastPathComponent().path)
        try JSONEncoder().encode(baseline).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
