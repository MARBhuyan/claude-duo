import Foundation

final class MemoryFixture: SettingsSyncTransport {
    let org: String
    var files: [String: String]
    var calls: [String] = []
    var submitted: String?
    var importFailure: Error?
    private let lock = NSLock()
    init(org: String, files: [String: String]) { self.org = org; self.files = files }
    func request(_ method: String, _ path: String, body: Data?, contentType: String?) async throws -> Data {
        guard SyncPolicy.permits(method, path, org: org) else { throw SettingsSyncError("Blocked fixture route") }
        lock.withLock { calls.append("\(method) \(path)") }
        if path.hasSuffix("/melange/list") {
            let rows: [SyncJSON] = files.keys.sorted().map { .object(["path": .string($0), "project_uuid": .null]) }
            return try SyncJSON.data(.object(["data": .array(rows)]))
        }
        if path.hasSuffix("/melange/read") {
            let request = try JSONDecoder().decode(SyncJSON.self, from: body!)
            let path = request["path"].string!
            return try SyncJSON.data(.object(["path": .string(path), "content": .string(files[path]!)]))
        }
        if path.hasSuffix("/melange/import_external") {
            if let importFailure { throw importFailure }
            let request = try JSONDecoder().decode(SyncJSON.self, from: body!)
            submitted = request["raw_export"].string
            return try SyncJSON.data(.object(["status": .string("pending")]))
        }
        throw SettingsSyncError("Unexpected fixture route")
    }
}

@main
struct MemorySyncTests {
    static func main() async throws {
        let personal = MemoryFixture(org: "personal", files: ["areas/work.md": "Work A", "topics/new.md": "New B"])
        let office = MemoryFixture(org: "office", files: ["areas/work.md": "Office paraphrase", "topics/office.md": "Office only"])
        let plan = try await MemorySyncPlan.build(sourceAPI: personal, targetAPI: office, baseline: [:])
        precondition(plan.candidates.map(\.path) == ["topics/new.md"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("memory-sync-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let from = UUID(), to = UUID()
        let pending = MemorySyncHistory.pendingURL(root: root, source: from, target: to)
        let result = try await MemorySyncResult.apply(plan, sourceAPI: personal, targetAPI: office, backupRoot: root, pendingURL: pending)
        precondition(office.submitted?.contains("New B") == true)
        precondition(office.submitted?.contains("Office paraphrase") == false)
        precondition(office.calls.allSatisfy { !$0.contains("delete") && !$0.contains("reset") && !$0.contains("edit") })
        precondition(result.baseline.keys.sorted() == ["areas/work.md"], "pending topics must not advance baseline")
        let receipt = try MemorySyncHistory.pending(root: root, source: from, target: to)
        precondition(receipt?.status == "pending" && receipt?.topicCount == 1)
        let text = try String(contentsOf: result.folder!.appendingPathComponent("submitted-memory.txt"), encoding: .utf8)
        precondition(text == MemorySyncPlan.importText(plan.batch), "backup must be raw UTF-8")
        let mode = try FileManager.default.attributesOfItem(atPath: pending.path)[.posixPermissions] as! NSNumber
        precondition(mode.intValue == 0o600)
        let retry = try await MemorySyncPlan.build(sourceAPI: personal, targetAPI: office, baseline: result.baseline)
        precondition(retry.candidates.map(\.path) == ["topics/new.md"])
        let writesBefore = office.calls.filter { $0.hasSuffix("/melange/import_external") }.count
        do {
            _ = try await MemorySyncResult.apply(retry, sourceAPI: personal, targetAPI: office, backupRoot: root, pendingURL: pending)
            preconditionFailure("pending import was submitted twice")
        } catch { precondition(error.localizedDescription.contains("previous memory request")) }
        precondition(office.calls.filter { $0.hasSuffix("/melange/import_external") }.count == writesBefore)
        print("PASS: pending import is unverified, private receipt/raw backup, duplicate submission blocked")

        office.files["topics/new.md"] = "New B paraphrased"
        try MemorySyncHistory.resolvePending(root: root, source: from, target: to, reviewed: true)
        precondition(!MemorySyncHistory.hasPending(root: root, source: from, target: to))
        let reviewed = MemorySyncHistory.load(root: root, source: from, target: to)
        let repeatPlan = try await MemorySyncPlan.build(sourceAPI: personal, targetAPI: office, baseline: reviewed)
        precondition(repeatPlan.candidates.isEmpty)
        personal.files["areas/work.md"] = "Work A updated"
        let updatePlan = try await MemorySyncPlan.build(sourceAPI: personal, targetAPI: office, baseline: reviewed)
        precondition(updatePlan.candidates.map(\.path) == ["areas/work.md"])
        let reverse = try await MemorySyncPlan.build(sourceAPI: office, targetAPI: personal, baseline: [:])
        precondition(reverse.candidates.map(\.path) == ["topics/office.md"])
        print("PASS: explicit review, repeat no-op, tracked updates and reverse direction")

        for failure in [URLError(.networkConnectionLost) as Error, SyncHTTPError(status: 400, method: "POST", route: "/melange/import_external") as Error] {
            office.importFailure = failure
            do {
                _ = try await MemorySyncResult.apply(updatePlan, sourceAPI: personal, targetAPI: office, backupRoot: root, pendingURL: pending)
                preconditionFailure("failed import accepted")
            } catch { precondition(error is SyncRunFailure) }
            let failed = try MemorySyncHistory.pending(root: root, source: from, target: to)!
            precondition(failed.status == (failure is SyncHTTPError ? "rejected" : "unknown"))
            precondition(MemorySyncHistory.load(root: root, source: from, target: to) == reviewed)
            if failed.status == "rejected" {
                do { try MemorySyncHistory.resolvePending(root: root, source: from, target: to, reviewed: true); preconditionFailure("rejected import reviewed") }
                catch { precondition(error.localizedDescription.contains("rejected")) }
            }
            try MemorySyncHistory.resolvePending(root: root, source: from, target: to, reviewed: false)
            precondition(MemorySyncHistory.load(root: root, source: from, target: to) == reviewed)
        }
        print("PASS: network ambiguity and HTTP rejection keep receipt; retry never advances history")
        try Data("broken".utf8).write(to: pending)
        precondition(MemorySyncHistory.hasPending(root: root, source: from, target: to))
        do { _ = try MemorySyncHistory.pending(root: root, source: from, target: to); preconditionFailure("corrupt receipt accepted") }
        catch { }
        try MemorySyncHistory.resolvePending(root: root, source: from, target: to, reviewed: false)
        precondition(!MemorySyncHistory.hasPending(root: root, source: from, target: to))
        print("PASS: corrupt receipt blocks submission and can be explicitly cleared")
    }
}
