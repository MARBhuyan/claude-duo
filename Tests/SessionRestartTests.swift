import Foundation

@main
enum SessionRestartTests {
    static func main() throws {
        let account = UUID()
        let email = "person@example.test"
        let reset = Date()
        let before = reset.addingTimeInterval(-60)
        let after = reset.addingTimeInterval(60)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        var checks = 0
        func check(_ assertion: @autoclosure () throws -> Bool, _ label: String) throws {
            guard try assertion() else { throw AppError("FAILED: " + label) }
            checks += 1
        }

        var result = FetchResult(usage: Usage(fiveHour: 99, fiveHourResets: reset, sevenDay: 35,
                                              sevenDayResets: nil, fetchedAt: before),
                                 orgId: account.uuidString, email: email, usageCheckedAfter: before,
                                 sessionWindowEmpty: false, weeklyCapacityAvailable: true)
        try check(SessionRestartWindow.observe(result, at: before) != nil, "99% arms an active window")
        result.usage.fiveHour = 1
        try check(SessionRestartWindow.observe(result, at: before) != nil, "1% arms an active window")
        result.usage.cached = true
        try check(SessionRestartWindow.observe(result, at: before) == nil, "cached usage does not arm")
        result.usage.cached = false
        let window = try SessionRestartWindow.observe(result, at: before).unwrap()
        try check(SessionRestartWindow.observe(result, at: after) == nil, "past window does not arm")
        try check(JSONDecoder().decode(SessionRestartWindow.self, from: JSONEncoder().encode(window)) == window,
                  "waiting window survives a state round trip")
        try check(JSONDecoder().decode(Settings.self, from: Data("{}".utf8)).sessionRestartProfile == nil,
                  "legacy settings default to off")

        result.usage.fiveHour = nil
        result.usage.fiveHourResets = nil
        result.usage.fetchedAt = after
        result.sessionWindowEmpty = true
        try check(!window.canSend(result, at: after), "request started before reset")
        result.usageCheckedAfter = after
        try check(!window.canSend(result, at: before), "never send before reset")
        try check(!window.canSend(result, at: reset.addingTimeInterval(59)), "wait one minute after reset")
        try check(window.canSend(result, at: after), "confirmed fresh reset can send")
        try check(window.canSend(result, at: reset.addingTimeInterval(1801)), "confirmed idle window can start after wake")
        let idle = try SessionRestartWindow.idle(result).unwrap()
        try check(idle.canSend(result, at: after), "confirmed idle can start without a previous reset")
        try check(idle.claim(in: root), "initial idle can be claimed once")
        try check(!idle.claim(in: root), "initial idle cannot be claimed again")
        result.weeklyCapacityAvailable = false
        try check(!window.canSend(result, at: after), "weekly limit blocks send")
        try check(SessionRestartWindow.idle(result) == nil, "weekly limit blocks idle startup")
        result.weeklyCapacityAvailable = true
        result.email = "other@example.test"
        try check(!window.canSend(result, at: after), "wrong account blocks send")
        result.email = email
        result.sessionWindowEmpty = false
        try check(!window.canSend(result, at: after), "an active or unknown window blocks send")

        let auth: [String: Any] = ["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty",
                                  "email": email.uppercased(), "orgId": account.uuidString, "subscriptionType": "max"]
        let authData = try JSONSerialization.data(withJSONObject: auth)
        try check(SessionRestartCLI.matchesAuth(authData, window: window), "matching subscription login")
        var wrongAuth = auth
        wrongAuth["orgId"] = UUID().uuidString
        try check(!SessionRestartCLI.matchesAuth(JSONSerialization.data(withJSONObject: wrongAuth), window: window),
                  "another organization is rejected")
        wrongAuth = auth
        wrongAuth["authMethod"] = "api_key"
        try check(!SessionRestartCLI.matchesAuth(JSONSerialization.data(withJSONObject: wrongAuth), window: window),
                  "API key is rejected")
        try check(window.claim(in: root), "first attempt is claimed")
        try check(!window.claim(in: root), "same reset cannot be claimed twice")
        try check(SessionRestartWindow(org: account, email: "other@example.test", reset: reset).claim(in: root),
                  "another member of the same organization can claim independently")

        let executable = root.appendingPathComponent("fixture-cli")
        let fakeCLI = """
        #!/bin/sh
        if [ "$1" = auth ] && [ "$2" = status ]; then
            [ "$USER" = '\(NSUserName())' ] || exit 1
            printf '%s' '\(String(decoding: authData, as: UTF8.self))'
            exit 0
        fi
        [ "$#" = 9 ] && [ "$1" = --safe-mode ] && [ "$2" = --print ] &&
        [ "$3" = --tools ] && [ -z "$4" ] && [ "$5" = --max-turns ] &&
        [ "$6" = 1 ] && [ "$7" = --no-session-persistence ] && [ "$8" = -- ] &&
        [ "$9" = 'Reply with Ready.' ]
        """
        try Data(fakeCLI.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let cli = SessionRestartCLI(executable: executable, directory: root)
        try check(cli.matches(window), "CLI auth subprocess checks account and organization")
        try cli.send()
        checks += 1
        print("PASS \(checks) session-restart fixture checks. No live Claude messages sent.")
    }
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let value = self else { throw AppError("Expected a non-nil test value.") }
        return value
    }
}
