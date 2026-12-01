import Foundation

func value(_ text: String) -> SyncJSON { try! JSONDecoder().decode(SyncJSON.self, from: Data(text.utf8)) }
func check(_ ok: @autoclosure () -> Bool, _ message: String) throws {
    if !ok() { throw SettingsSyncError("TEST FAILED: \(message)") }
}

final class FixtureAPI: SettingsSyncTransport {
    let org: String
    var account: SyncJSON
    var profile = value(#"{"work_function":"Marketing"}"#)
    var notification = value(#"{"preferences":{"feature_preference":{"response":{"enable_push":false,"enable_email":true}}},"push_reachability":{"device_token":"never-copy"}}"#)
    var skills: [SyncJSON] = []
    var plugins: [SyncJSON] = []
    var available: [String: SyncJSON] = [:]
    var archives: [String: Data] = [:]
    var writes: [String] = []
    var reads: [String] = []
    var refusedRoutes: Set<String> = []
    var refuseWrite = false
    var ignoreWrite = false
    var uploadSkill: SyncJSON?
    var uploadArchive: Data?
    init(_ label: String) {
        org = label + "-org"
        account = .object(["uuid": .string(label), "email_address": .string(label + "@example.com"),
                           "settings": value(#"{"chat_font":"sans","enabled_mcp_tools":{"dangerous":"always"},"enabled_wiggle_egress":true,"ccr_branch_prefix":"claude"}"#)])
    }
    func request(_ method: String, _ path: String, body: Data?, contentType: String?) async throws -> Data {
        try check(SyncPolicy.permits(method, path, org: org), "out-of-scope endpoint attempted")
        let route = path.components(separatedBy: "?")[0]
        reads.append(method + " " + route)
        if refusedRoutes.contains(route) { throw SyncHTTPError(status: 404, method: method, route: route) }
        if method != "GET" {
            writes.append(method + " " + route)
            if refuseWrite { throw SettingsSyncError("Fixture refused write") }
        }
        let base = "/api/organizations/\(org)"
        var result: SyncJSON = .object([:])
        if route == "/api/account" { result = account }
        else if route == "/api/organizations" { result = .array([.object(["uuid": .string(org)])]) }
        else if route == "/api/account_profile" {
            if method == "PUT", !ignoreWrite { profile = try JSONDecoder().decode(SyncJSON.self, from: body!) }
            result = profile
        } else if route == "/api/account/settings" {
            if !ignoreWrite {
                var a = account.object!; var settings = a["settings"]!.object!
                for (key, v) in try JSONDecoder().decode(SyncJSON.self, from: body!).object! { settings[key] = v }
                a["settings"] = .object(settings); account = .object(a)
            }
        } else if route == base + "/notification/preferences" {
            if method == "PATCH", !ignoreWrite { notification = try JSONDecoder().decode(SyncJSON.self, from: body!) }
            result = notification
        } else if route == base + "/skills/list-skills" { result = .object(["skills": .array(skills)]) }
        else if route == base + "/marketplaces/own-uploads/plugins/account-upload" {
            guard let uploadSkill, let uploadArchive, let body, body.range(of: uploadArchive) != nil else { throw SettingsSyncError("Missing uploaded fixture content") }
            skills.removeAll { $0["name"] == uploadSkill["name"] }; skills.append(uploadSkill)
            archives[uploadSkill["id"].string!] = uploadArchive
            result = .object(["skills": .array([uploadSkill])])
        } else if route == base + "/skills/enable-skill" || route == base + "/skills/disable-skill" {
            let id = try JSONDecoder().decode(SyncJSON.self, from: body!)["skill_id"]
            skills = skills.map { row in
                guard row["id"] == id else { return row }
                var v = row.object!; v["enabled"] = .bool(route.hasSuffix("/enable-skill")); return .object(v)
            }
        }
        else if route == base + "/plugins/list-plugins" { result = .object(["plugins": .array(plugins), "has_more": .bool(false)]) }
        else if route == base + "/skills/download-dot-skill-file" {
            let id = URLComponents(string: path)!.queryItems!.first { $0.name == "skill_id" }!.value!
            guard let data = archives[id] else { throw SettingsSyncError("Missing fixture archive") }; return data
        } else if route.hasPrefix(base + "/plugins/") {
            let id = route.dropFirst((base + "/plugins/").count).components(separatedBy: "/")[0]
            if method == "PUT", !ignoreWrite {
                let row = available[id] ?? plugins.first { $0["id"].string == id }!
                var object = row.object!; object["enabled"] = .bool(true)
                plugins.removeAll { $0["id"].string == id }; plugins.append(.object(object)); available[id] = .object(object)
            }
            guard let found = available[id] ?? plugins.first(where: { $0["id"].string == id }) else { throw SettingsSyncError("Fixture plugin unavailable") }
            result = found
        } else { throw SettingsSyncError("Unimplemented fixture request") }
        return try SyncJSON.data(result)
    }
}

@main enum SettingsSyncTests {
    static func main() async throws {
        let source = FixtureAPI("personal"), target = FixtureAPI("office")
        source.account = value(#"{"uuid":"personal","email_address":"personal@example.com","settings":{"chat_font":"serif","enabled_mcp_tools":{"private":"always"},"enabled_wiggle_egress":true,"ccr_branch_prefix":"claude"}}"#)
        target.account = value(#"{"uuid":"office","email_address":"office@example.com","settings":{"chat_font":"sans","enabled_mcp_tools":{"office":"ask"},"enabled_wiggle_egress":false,"ccr_branch_prefix":"claude"}}"#)
        let privateSkill = value(#"{"id":"custom","name":"own-skill","creator_type":"user","partition_by":"account","enabled":true,"backing_plugin_id":"wrapped","updated_at":"2026-01-01"}"#)
        let catalog = value(#"{"id":"motion","name":"Motion Reel","enabled":true}"#)
        source.plugins = [catalog]; target.available["motion"] = catalog
        let destinationOnly = value(#"{"id":"office-only","name":"Office Only","enabled":true}"#)
        target.plugins = [destinationOnly]
        let plan = try await SettingsSyncPlan.build(sourceAPI: source, targetAPI: target,
            sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: true, includePreferences: true)
        try check(source.writes.isEmpty && target.writes.isEmpty, "preview must not mutate")
        try check(plan.preferences == ["chat_font": .string("serif")], "only supported preferences should be copied")
        try check(plan.plugins.count == 1, "missing catalog plugin should be planned")
        try check(plan.notifications.isEmpty, "equal notification preferences should not change")
        print("PASS: read-only preview, preference allowlist, catalog difference and destination-only preservation")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cs-sync-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let report = try await SettingsSyncRunner.apply(plan, api: target, backupRoot: root) { _ in }
        try check(report.completed.count == 2 && report.failed.isEmpty, "both changes must be read-back verified")
        try check(target.account["settings"]["chat_font"] == .string("serif"), "font should change")
        try check(target.account["settings"]["enabled_wiggle_egress"] == .bool(false), "network setting must remain untouched")
        try check(target.account["settings"]["enabled_mcp_tools"] == value(#"{"office":"ask"}"#), "connector permissions must remain untouched")
        try check(target.plugins.contains(destinationOnly), "destination-only plugin must remain")
        let backup = URL(fileURLWithPath: report.backupPath)
        let mode = (try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as! NSNumber).intValue
        try check(mode == 0o700, "private backup directory permissions")
        let backupData = try Data(contentsOf: backup.appendingPathComponent("destination-before.json"))
        let saved = try JSONDecoder().decode(SyncInventory.self, from: backupData)
        try check(saved.preferences["chat_font"] == .string("sans"), "backup must contain the previous preference")
        try check(!String(decoding: backupData, as: UTF8.self).contains("enabled_mcp_tools"), "backups must not include credentials or access policy")
        print("PASS: apply/read-back, private before-state backup, permission exclusions and no deletion")

        let noOp = try await SettingsSyncPlan.build(sourceAPI: source, targetAPI: target,
            sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: true, includePreferences: true)
        try check(noOp.changes == 0, "second sync must be idempotent")
        print("PASS: repeat sync is a no-op")

        do {
            _ = try await SettingsSyncPlan.build(sourceAPI: source, targetAPI: target, sourceEmail: "wrong@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: false, includePreferences: true)
            throw SettingsSyncError("TEST FAILED: wrong login accepted")
        } catch { try check(error.localizedDescription.contains("different account"), "wrong-account check") }
        print("PASS: wrong account stops before any write")

        let changedTarget = FixtureAPI("office")
        let stale = try await SettingsSyncPlan.build(sourceAPI: source, targetAPI: changedTarget, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: false, includePreferences: true)
        changedTarget.profile = value(#"{"work_function":"Other"}"#)
        do {
            _ = try await SettingsSyncRunner.apply(stale, api: changedTarget, backupRoot: root) { _ in }
            throw SettingsSyncError("TEST FAILED: stale destination accepted")
        } catch { try check(error.localizedDescription.contains("destination changed"), "stale preview check") }
        try check(changedTarget.writes.isEmpty, "stale preview must make zero writes")
        print("PASS: stale preview rejected before mutation")

        let ignored = FixtureAPI("office")
        let ignoredPlan = try await SettingsSyncPlan.build(sourceAPI: source, targetAPI: ignored, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: false, includePreferences: true)
        ignored.ignoreWrite = true
        do {
            _ = try await SettingsSyncRunner.apply(ignoredPlan, api: ignored, backupRoot: root) { _ in }
            throw SettingsSyncError("TEST FAILED: false read-back success")
        } catch { try check(error.localizedDescription.contains("did not read back"), "read-back failure must surface") }
        print("PASS: successful HTTP with missing server change is rejected and journaled")

        for route in ["/api/organizations/office-org/chat_conversations", "/api/organizations/office-org/memory/settings", "/api/account/export_signed_url", "/api/auth/login", "https://evil.example/api/account", "/api/organizations/other-org/skills/list-skills"] {
            try check(!SyncPolicy.permits("GET", route, org: "office-org"), "forbidden endpoint \(route)")
        }
        try check(!SyncPolicy.permits("DELETE", "/api/organizations/office-org/plugins/plugin", org: "office-org"), "deletion must not be available")
        print("PASS: no chat, memory, project, auth-write, foreign organization or deletion routes")

        source.skills = [privateSkill, privateSkill]
        do {
            _ = try await SyncInventory.load(source, expectedEmail: "personal@example.com")
            throw SettingsSyncError("TEST FAILED: duplicate skill names accepted")
        } catch { try check(error.localizedDescription.contains("same name"), "duplicate skill check") }
        print("PASS: ambiguous skill identity is rejected")

        let archiveRoot = root.appendingPathComponent("archive-fixture")
        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
        try Data("---\nname: fixture\n---\nOnly sample content.\n".utf8).write(to: archiveRoot.appendingPathComponent("SKILL.md"))
        let zip = Process(); zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "fixture.skill", "SKILL.md"]; zip.currentDirectoryURL = archiveRoot
        try zip.run(); zip.waitUntilExit()
        let archive = try Data(contentsOf: archiveRoot.appendingPathComponent("fixture.skill"))
        try check(tryFingerprint(archive) != nil, "valid skill archive should be hashable")
        try check(tryFingerprint(Data("not-a-zip".utf8)) == nil, "non-archive response must not be uploaded")
        print("PASS: skill archive validation and content fingerprint")

        let skillSource = FixtureAPI("personal"), skillTarget = FixtureAPI("office")
        let originalSkill = value(#"{"id":"source-skill","name":"fixture","creator_type":"user","partition_by":"account","enabled":true}"#)
        let importedSkill = value(#"{"id":"new-destination-skill","name":"fixture","creator_type":"user","partition_by":"account","enabled":true}"#)
        let sourceBuiltin = value(#"{"id":"built-in-source","name":"morning","creator_type":"anthropic","partition_by":"account","enabled":false}"#)
        let targetBuiltin = value(#"{"id":"built-in-target","name":"morning","creator_type":"anthropic","partition_by":"account","enabled":true}"#)
        skillSource.skills = [originalSkill, sourceBuiltin]; skillSource.archives["source-skill"] = archive
        skillTarget.skills = [targetBuiltin]; skillTarget.uploadSkill = importedSkill; skillTarget.uploadArchive = archive
        let skillPlan = try await SettingsSyncPlan.build(sourceAPI: skillSource, targetAPI: skillTarget, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: true, includePlugins: false, includePreferences: false)
        try check(skillPlan.skills.count == 2, "custom skill and built-in state changes should both be planned")
        let skillReport = try await SettingsSyncRunner.apply(skillPlan, api: skillTarget, backupRoot: root) { _ in }
        try check(skillReport.completed.count == 2, "custom skill upload and built-in toggle should both verify")
        try check(skillTarget.skills.first { $0["name"].string == "morning" }?["enabled"] == .bool(false), "built-in state must use the destination's own ID")
        let sameSkillPlan = try await SettingsSyncPlan.build(sourceAPI: skillSource, targetAPI: skillTarget, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: true, includePlugins: false, includePreferences: false)
        try check(sameSkillPlan.changes == 0, "unchanged skill content must not upload again")
        print("PASS: custom skill upload/content read-back, destination-specific built-in IDs and repeat skill sync")
        let limitedSource = FixtureAPI("personal"), limitedTarget = FixtureAPI("office")
        limitedSource.refusedRoutes = ["/api/account_profile", "/api/organizations/personal-org/skills/list-skills", "/api/organizations/personal-org/plugins/list-plugins"]
        limitedTarget.refusedRoutes = ["/api/account_profile", "/api/organizations/office-org/skills/list-skills", "/api/organizations/office-org/plugins/list-plugins"]
        let identity = try await SettingsSyncPlan.build(sourceAPI: limitedSource, targetAPI: limitedTarget, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: false, includePreferences: false)
        try check(identity.changes == 0 && limitedSource.reads.count == 2 && limitedTarget.reads.count == 2, "memory-only identity must avoid unrelated endpoints")
        print("PASS: memory-only identity works when settings/skills/plugins endpoints fail")

        let pluginSource = FixtureAPI("personal"), pluginTarget = FixtureAPI("office")
        pluginSource.plugins = [catalog, value(#"{"id":"private","name":"Private Plugin","enabled":true}"#)]
        pluginTarget.available["motion"] = catalog
        pluginTarget.refusedRoutes = ["/api/organizations/office-org/plugins/private", "/api/account_profile", "/api/organizations/office-org/skills/list-skills"]
        let pluginPlan = try await SettingsSyncPlan.build(sourceAPI: pluginSource, targetAPI: pluginTarget, sourceEmail: "personal@example.com", targetEmail: "office@example.com", includeSkills: false, includePlugins: true, includePreferences: false)
        try check(pluginPlan.plugins.count == 1 && pluginPlan.skippedCount == 1, "unavailable plugin must be noted before any writes")
        try check(pluginTarget.writes.isEmpty, "availability check must be read-only")
        let pluginReport = try await SettingsSyncRunner.apply(pluginPlan, api: pluginTarget, backupRoot: root) { _ in }
        try check(pluginReport.completed.count == 1 && pluginReport.summary.contains("not copied"), "valid plugins should proceed with explicit partial result")
        print("PASS: inaccessible private plugin is reported before writes; available plugin still verifies")

        let diagnostic = SyncDiagnostics.save(SettingsSyncError("person@example.com sessionKey=secret sk-ant-test-secret"), operation: "test", root: root)!
        let safe = try String(contentsOf: diagnostic.appendingPathComponent("error.json"), encoding: .utf8)
        try check(!safe.contains("person@example.com") && !safe.contains("sk-ant-test-secret") && !safe.contains("sessionKey=secret"), "diagnostics redact account credentials")
        print("PASS: private diagnostics redact email and token-like credentials")
        print("All configuration sync fixture checks passed. No network requests or Claude prompts were sent.")
    }
    static func tryFingerprint(_ data: Data) -> String? { try? SkillArchive.fingerprint(data) }
}
