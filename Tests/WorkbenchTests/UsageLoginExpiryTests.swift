import XCTest
import Darwin
@testable import Workbench

final class UsageLoginExpiryTests: XCTestCase {
    private func now() -> Date {
        Date(timeIntervalSince1970: 1_800_000_000)
    }

    func testLoginExpiryTextBoundariesAndLevels() {
        let current = now()
        XCTAssertNil(UsageMonitor.loginExpiryText(expiresAt: nil, now: current))

        let expired = UsageMonitor.loginExpiryText(expiresAt: current.addingTimeInterval(-1), now: current)
        XCTAssertEqual(expired?.text, "登入已過期")
        XCTAssertEqual(expired?.level, .expired)

        let exactlyTwoDays = UsageMonitor.loginExpiryText(
            expiresAt: current.addingTimeInterval(2 * 86_400), now: current
        )
        XCTAssertEqual(exactlyTwoDays?.level, .warning)

        let overTwoDays = UsageMonitor.loginExpiryText(
            expiresAt: current.addingTimeInterval(2.01 * 86_400), now: current
        )
        XCTAssertEqual(overTwoDays?.level, .normal)

        let onePointNineDays = UsageMonitor.loginExpiryText(
            expiresAt: current.addingTimeInterval(1.9 * 86_400), now: current
        )
        XCTAssertEqual(onePointNineDays?.text, "登入 1 天後到期")
        XCTAssertEqual(onePointNineDays?.level, .warning)

        let twelveHours = UsageMonitor.loginExpiryText(
            expiresAt: current.addingTimeInterval(12 * 3_600), now: current
        )
        XCTAssertEqual(twelveHours?.text, "登入 12 小時後到期")
        XCTAssertEqual(twelveHours?.level, .warning)

        let thirtyMinutes = UsageMonitor.loginExpiryText(
            expiresAt: current.addingTimeInterval(30 * 60), now: current
        )
        XCTAssertEqual(thirtyMinutes?.text, "登入 1 小時後到期")
        XCTAssertEqual(thirtyMinutes?.level, .warning)
    }

    func testClaudeLoginExpiryJSONParsesDateWithoutEmailInResult() throws {
        let output = #"{"loggedIn":true,"authMethod":"claude.ai","loginExpiresAt":"2026-11-18T16:00:42.873Z","email":"test@example.invalid"}"#
        let parsed = try XCTUnwrap(UsageMonitor.parseClaudeLoginExpiry(output))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expected = try XCTUnwrap(formatter.date(from: "2026-11-18T16:00:42.873Z"))

        XCTAssertEqual(parsed.expiresAt, expected)
        XCTAssertFalse(String(describing: type(of: parsed)).localizedCaseInsensitiveContains("email"))
        XCTAssertFalse(String(describing: parsed).localizedCaseInsensitiveContains("email"))
    }

    func testClaudeLoginExpiryJSONWithoutDateOrWithInvalidJSONReturnsNil() {
        XCTAssertNil(UsageMonitor.parseClaudeLoginExpiry(
            #"{"loggedIn":true,"authMethod":"apiKey","email":"test@example.invalid"}"#
        ))
        XCTAssertNil(UsageMonitor.parseClaudeLoginExpiry("not-json"))
    }

    func testClaudeOverrideIsIgnoredOutsideTestLaunch() {
        let stateArguments = ["codenv", "--state-dir", "/tmp/exam-state"]
        XCTAssertNil(UsageMonitor.claudePath(environment: [:], arguments: stateArguments))

        XCTAssertNotEqual(
            UsageMonitor.claudePath(
                environment: ["CODENV_CLAUDE_PATH": "/tmp/fake-claude"], arguments: ["codenv"]
            ),
            "/tmp/fake-claude"
        )
    }

    func testExternalCommandTimeoutKillsChildProcessGroup() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("usage-command-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let script = root.appendingPathComponent("sleep-child.sh")
        let pidFile = root.appendingPathComponent("child.pid")
        defer {
            if let pidText = try? String(contentsOf: pidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let childPID = Int32(pidText), isProcessAlive(pid_t(childPID)) {
                _ = Darwin.kill(pid_t(childPID), SIGKILL)
            }
            try? FileManager.default.removeItem(at: root)
        }
        try "#!/bin/sh\n/bin/sleep 30 &\nprintf '%s\\n' \"$!\" > \"$CHILD_PID_FILE\"\nwait\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var environment = ProcessInfo.processInfo.environment
        environment["CHILD_PID_FILE"] = pidFile.path
        let result = ExternalCommand.run(
            "/bin/sh",
            arguments: [script.path],
            timeout: 1,
            killGrace: 1,
            environment: environment
        )
        XCTAssertEqual(result?.timedOut, true)

        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = pid_t(try XCTUnwrap(Int32(pidText)))

        let deadline = Date().addingTimeInterval(2)
        while isProcessAlive(childPID) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(isProcessAlive(childPID), "逾時後假腳本的 sleep 子程序應已不存在")
    }

    private func isProcessAlive(_ pid: pid_t) -> Bool {
        errno = 0
        return Darwin.kill(pid, 0) == 0 || errno != ESRCH
    }
}
