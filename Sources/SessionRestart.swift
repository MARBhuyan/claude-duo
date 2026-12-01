import Foundation
import CryptoKit
import Darwin

struct SessionRestartWindow: Codable, Equatable {
    let org: UUID
    let email: String
    let reset: Date

    static func observe(_ result: FetchResult, at now: Date) -> Self? {
        guard let org = UUID(uuidString: result.orgId), let email = result.email, !email.isEmpty,
              !result.usage.cached,
              let reset = result.usage.fiveHourResets, reset > now else { return nil }
        return Self(org: org, email: email, reset: reset)
    }

    static func idle(_ result: FetchResult) -> Self? {
        guard let org = UUID(uuidString: result.orgId), let email = result.email, !email.isEmpty,
              !result.usage.cached, result.sessionWindowEmpty, result.weeklyCapacityAvailable else { return nil }
        return Self(org: org, email: email, reset: .distantPast)
    }

    var sendAfter: Date { reset.addingTimeInterval(60) }

    func matches(_ result: FetchResult) -> Bool {
        UUID(uuidString: result.orgId) == org &&
            result.email?.caseInsensitiveCompare(email) == .orderedSame
    }

    func canSend(_ result: FetchResult, at now: Date) -> Bool {
        guard Self.idle(result) != nil, matches(result) else { return false }
        if reset == .distantPast { return true }
        return now >= sendAfter && result.usageCheckedAfter >= reset
    }

    // The directory creation is exclusive across running copies of Duo. Keep the claim
    // even if the CLI exits with an error, since the server may have received the prompt.
    func claim(in root: URL) throws -> Bool {
        let accountHash = SHA256.hash(data: Data(email.lowercased().utf8))
        let suffix = accountHash.map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent("\(org.uuidString)-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(String(Int64(reset.timeIntervalSince1970))).path
        if mkdir(path, 0o700) == 0 { return true }
        if errno == EEXIST { return false }
        throw AppError("Couldn’t record the restart attempt.")
    }
}

struct SessionRestartCLI {
    static let prompt = "Reply with Ready."
    let executable: URL
    let directory: URL

    static func locate(in directory: URL) -> Self? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = [home.appendingPathComponent(".local/bin/claude").path,
                     "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        return Self(executable: URL(fileURLWithPath: path), directory: directory)
    }

    func matches(_ window: SessionRestartWindow) throws -> Bool {
        let output = Pipe()
        let status = try run(["auth", "status"], stdout: output)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return status == 0 && Self.matchesAuth(data, window: window)
    }

    static func matchesAuth(_ data: Data, window: SessionRestartWindow) -> Bool {
        guard let auth = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              auth["loggedIn"] as? Bool == true, auth["authMethod"] as? String == "claude.ai",
              auth["apiProvider"] as? String == "firstParty",
              let subscription = auth["subscriptionType"] as? String, !subscription.isEmpty,
              let org = (auth["orgId"] as? String).flatMap(UUID.init(uuidString:)),
              let email = auth["email"] as? String else { return false }
        return org == window.org && email.caseInsensitiveCompare(window.email) == .orderedSame
    }

    func send() throws {
        let status = try run(["--safe-mode", "--print", "--tools", "", "--max-turns", "1",
                              "--no-session-persistence", "--", Self.prompt], stdout: FileHandle.nullDevice)
        guard status == 0 else { throw AppError("Claude Code could not confirm delivery.") }
    }

    private func run(_ args: [String], stdout: Any) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.arguments = args
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "USER": NSUserName(),
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "LANG": "en_US.UTF-8"
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            throw AppError("Claude Code timed out.")
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
