import Darwin
import XCTest
@testable import Codenotch

final class AntigravityCLITests: XCTestCase {
    private static let quotaTSV = """
        Gemini Models\tWeekly Limit Remaining\t98%\t2026-12-08T06:05:06Z
        Gemini Models\tFive Hour Limit Remaining\t92%\t2026-12-01T11:05:06Z
        Claude and GPT models\tWeekly Limit Remaining\t41%\t2026-12-07T02:38:04Z
        Claude and GPT models\tFive Hour Limit Remaining\t55%\t2026-12-01T07:47:44Z
        """

    func testOfficialTSVNormalizesTheFourQuotaWindows() throws {
        let windows = try AntigravityCLI.parseQuota(Self.quotaTSV)
        XCTAssertEqual(windows.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(windows.map(\.group), ["Gemini Models", "Gemini Models", "Claude and GPT models", "Claude and GPT models"])
        XCTAssertEqual(windows.map(\.label), ["5-hour Limit", "Weekly Limit", "5-hour Limit", "Weekly Limit"])
        let fiveHours: TimeInterval = 5 * 3600
        let oneWeek: TimeInterval = 7 * 86400
        XCTAssertEqual(windows.map(\.duration), [fiveHours, oneWeek, fiveHours, oneWeek])
        for (window, used) in zip(windows, [0.08, 0.02, 0.45, 0.59]) {
            XCTAssertEqual(try XCTUnwrap(window.usedFraction), used, accuracy: 1e-10)
        }
        let dates = ISO8601DateFormatter()
        let expectedResets = ["2026-12-01T11:05:06Z", "2026-12-08T06:05:06Z",
                              "2026-12-01T07:47:44Z", "2026-12-07T02:38:04Z"]
        XCTAssertEqual(windows.map(\.resetsAt), expectedResets.map(dates.date(from:)))
    }

    func testRolledOverWindowRetainsItsReadingWithoutAnEpochReset() throws {
        let report = Self.quotaTSV.replacingOccurrences(
            of: "Claude and GPT models\tFive Hour Limit Remaining\t55%\t2026-12-01T07:47:44Z",
            with: "Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z"
        )
        let windows = try AntigravityCLI.parseQuota(report)
        XCTAssertEqual(windows.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        let rolledOver = try XCTUnwrap(windows.first { $0.id == "3p-5h" })
        XCTAssertEqual(rolledOver.usedFraction, 0)
        XCTAssertNil(rolledOver.resetsAt)
        XCTAssertEqual(windows.compactMap(\.resetsAt).count, 3)
    }

    func testTextReportRecognizesAnExplicitFullBalanceAndIgnoresUnknownWindows() throws {
        let text = """
            \u{1B}[32mQuota:\u{1B}[0m
            Gemini Models          Monthly Limit Remaining     92%   2026-10-10T22:31:00Z
            Gemini 4 Argon          Weekly Limit Remaining     64%   2026-10-10T22:31:00Z
            Claude and GPT models  Five Hour Limit Remaining  100%   2026-10-10T22:31:00+11:00
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let windows = try AntigravityCLI.parseQuota(text)
        XCTAssertEqual(windows.map(\.id), ["3p-5h"])
        XCTAssertEqual(windows[0].usedFraction, 0)
        XCTAssertEqual(windows[0].resetsAt, ISO8601DateFormatter().date(from: "2026-10-10T11:31:00Z"))
    }

    func testOnlyRecognizedWellFormedUnambiguousQuotasCanSucceed() throws {
        let argon = "Gemini 4 Argon\tGemini 4 Argon Weekly Limit\t64%\t2026-10-31T20:59:36Z"
        let unknown = "Some Gemini Models\tWeekly Limit Remaining\t64%\t2026-10-31T20:59:36Z"
        for unrecognized in ["", "   ", "Quota:\nSign in", argon, unknown] {
            XCTAssertThrowsError(try AntigravityCLI.parseQuota(unrecognized)) { error in
                XCTAssertEqual(error as? AntigravityCLI.Failure, .invalidQuota)
            }
        }
        XCTAssertEqual(try AntigravityCLI.parseQuota(Self.quotaTSV + "\n" + argon).count, 4)
        XCTAssertEqual(try AntigravityCLI.parseQuota(Self.quotaTSV + "\n" + unknown).count, 4)
    }

    func testOneUnusableWindowIsDroppedWithoutWithholdingTheOtherThree() throws {
        let weekly = "Gemini Models\tWeekly Limit Remaining\t98%\t2026-12-08T06:05:06Z"
        let unusable = [
            "Gemini Models\tWeekly Limit Remaining\t101%\t2026-12-08T06:05:06Z",
            "Gemini Models\tWeekly Limit Remaining\t-1%\t2026-12-08T06:05:06Z",
            "Gemini Models\tWeekly Limit Remaining\tNaN%\t2026-12-08T06:05:06Z",
            "Gemini Models\tWeekly Limit Remaining\t98%\tunavailable",
            "Gemini Models\tWeekly Limit Remaining\t98%"
        ]
        for row in unusable {
            let windows = try AntigravityCLI.parseQuota(Self.quotaTSV.replacingOccurrences(of: weekly, with: row))
            XCTAssertEqual(windows.map(\.id), ["gemini-5h", "3p-5h", "3p-weekly"], row)
            for (window, used) in zip(windows, [0.08, 0.45, 0.59]) {
                XCTAssertEqual(try XCTUnwrap(window.usedFraction), used, accuracy: 1e-10, row)
            }
            XCTAssertEqual(windows.compactMap(\.resetsAt).count, 3, row)
        }
        // Text reports normalize their columns before the same check runs.
        let text = "Quota:\n" + Self.quotaTSV.replacingOccurrences(of: "\t", with: "  ")
        let textWindows = try AntigravityCLI.parseQuota(text.replacingOccurrences(of: "98%", with: "101%"))
        XCTAssertEqual(textWindows.map(\.id), ["gemini-5h", "3p-5h", "3p-weekly"])
    }

    func testADuplicatedWindowIsDroppedWithoutChoosingEitherReading() throws {
        // The repeated row carries a different percentage, so a parser that
        // resolved the ambiguity would publish one of them.
        let duplicate = "Gemini Models\tWeekly Limit Remaining\t40%\t2026-12-08T06:05:06Z"
        let repeated = Self.quotaTSV + "\n" + duplicate
        for report in [repeated, "Quota:\n" + repeated.replacingOccurrences(of: "\t", with: "  ")] {
            let windows = try AntigravityCLI.parseQuota(report)
            XCTAssertEqual(windows.map(\.id), ["gemini-5h", "3p-5h", "3p-weekly"])
            for (window, used) in zip(windows, [0.08, 0.45, 0.59]) {
                XCTAssertEqual(try XCTUnwrap(window.usedFraction), used, accuracy: 1e-10)
            }
        }
    }

    func testAReportWithNoUsableWindowStillFails() {
        let everyWindowUnusable = """
            Gemini Models\tWeekly Limit Remaining\t101%\t2026-12-08T06:05:06Z
            Gemini Models\tFive Hour Limit Remaining\t92%\tunavailable
            Claude and GPT models\tWeekly Limit Remaining\tNaN%\t2026-12-07T02:38:04Z
            Claude and GPT models\tFive Hour Limit Remaining\t55%
            """
        for report in [everyWindowUnusable, Self.quotaTSV + "\n" + Self.quotaTSV] {
            XCTAssertThrowsError(try AntigravityCLI.parseQuota(report)) { error in
                XCTAssertEqual(error as? AntigravityCLI.Failure, .invalidQuota)
            }
        }
    }

    func testFullAndEmptyBalancesAreRealReadingsRatherThanMissingValues() throws {
        let report = """
            Gemini Models\tWeekly Limit Remaining\t100%\t2026-12-08T06:05:06Z
            Gemini Models\tFive Hour Limit Remaining\t0%\t2026-12-01T11:05:06Z
            """
        let windows = try AntigravityCLI.parseQuota(report)
        XCTAssertEqual(windows.map(\.id), ["gemini-5h", "gemini-weekly"])
        // 0% remaining is fully spent, and 100% remaining is an untouched
        // window that still reports a reset — neither is a missing value.
        XCTAssertEqual(windows[0].usedFraction, 1)
        XCTAssertEqual(windows[1].usedFraction, 0)
        let dates = ISO8601DateFormatter()
        XCTAssertEqual(windows[0].resetsAt, dates.date(from: "2026-12-01T11:05:06Z"))
        XCTAssertEqual(windows[1].resetsAt, dates.date(from: "2026-12-08T06:05:06Z"))
    }

    func testProxyPrecedenceIsPerSchemeAndPreservesTheEffectiveBypassList() {
        let inherited = ["HTTP_PROXY": "http://upper.test:9999", "http_proxy": "http://lower.test:9999",
                         "HTTPS_PROXY": "  ", "NO_PROXY": " custom.test, LOCALHOST ", "no_proxy": "*",
                         "AGY_CLI_DISABLE_AUTO_UPDATE": "false", "ALL_PROXY": "socks5://example.test:8080",
                         "HOME": "/example/home"]
        let command = AntigravityCLI.commandEnvironment(inherited, systemProxy: [
            "HTTPEnable": 1, "HTTPProxy": "sys-http.test", "HTTPPort": 8888,
            "HTTPSEnable": 1, "HTTPSProxy": "2001:db8::1", "HTTPSPort": 7777,
            "ExceptionsList": ["*.local", "169.254/16", "192.0.2.5", "2001:db8::/32", "exact.test", "*", "foo,bar"],
            "ExcludeSimpleHostnames": 1
        ])

        XCTAssertEqual(command["HTTP_PROXY"], "http://upper.test:9999")
        XCTAssertEqual(command["http_proxy"], command["HTTP_PROXY"])
        XCTAssertEqual(command["HTTPS_PROXY"], "http://[2001:db8::1]:7777")
        XCTAssertEqual(command["https_proxy"], command["HTTPS_PROXY"])
        XCTAssertEqual(command["NO_PROXY"], "custom.test,LOCALHOST,127.0.0.1,::1,.local,169.254.0.0/16,192.0.2.5,2001:db8::/32")
        XCTAssertEqual(command["no_proxy"], command["NO_PROXY"])
        XCTAssertEqual(command["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertEqual(command["ALL_PROXY"], inherited["ALL_PROXY"])
        XCTAssertEqual(command["HOME"], inherited["HOME"])
    }

    func testLowercaseExplicitProxyWinsOverSystemAndDisabledOrUnsupportedSettingsDoNotSupplyOne() {
        let command = AntigravityCLI.commandEnvironment(["HTTPS_PROXY": "", "https_proxy": "http://custom.test:8080",
                                                        "no_proxy": "*, localhost"], systemProxy: [
            "HTTPEnable": 0, "HTTPProxy": "disabled.test", "HTTPPort": 8081,
            "HTTPSEnable": 1, "HTTPSProxy": "sys.test", "HTTPSPort": 8082,
            "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://config.test/pac",
            "SOCKSEnable": 1, "SOCKSProxy": "socks.test", "SOCKSPort": 8083,
            "ExceptionsList": ["*.local"]
        ])
        XCTAssertNil(command["HTTP_PROXY"])
        XCTAssertEqual(command["HTTPS_PROXY"], "http://custom.test:8080")
        XCTAssertEqual(command["NO_PROXY"], "*,localhost,127.0.0.1,::1")
    }

    func testAbsentAndUnsafeDiscoveryReturnNilWithoutPreparingACommand() async throws {
        let temp = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let nonExecutable = temp.appendingPathComponent("not-executable")
        try Data().write(to: nonExecutable)
        for path in [nil, "bin/agy", "", temp.path, nonExecutable.path, temp.appendingPathComponent("missing").path] {
            let windows = try await AntigravityCLI.readQuota(locate: { path }, environment: {
                XCTFail("An unavailable CLI should not prepare the command environment")
                return [:]
            })
            XCTAssertNil(windows)
        }
    }

    func testRunnerUsesSessionOverrideNullStdinAndIsolatedWorkingDirectory() async throws {
        let temp = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let cwdFile = temp.appendingPathComponent("cwd")
        let binary = try makeCLI(in: temp, script: """
            [ "$#" -eq 7 ] && [ "$1" = '--sandbox' ] && [ "$2" = '--print-timeout' ] &&
                [ "$3" = '25s' ] && [ "$4" = '--settings' ] && [ "$5" = '{"disableSlashCommands":false}' ] &&
                [ "$6" = '--print' ] && [ "$7" = '/usage' ] || exit 10
            if read -r input; then exit 11; fi
            [ -z "$(/bin/ls -A)" ] || exit 12
            [ "$HTTP_PROXY" = 'http://proxy.test:8080' ] && [ "$NO_PROXY" = 'localhost,127.0.0.1,::1' ] &&
                [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = 'true' ] || exit 13
            printf '%s' "$PWD" > "$CWD_FILE"
            /usr/bin/head -c 131072 /dev/zero >&2
            /bin/cat <<'QUOTA'
            \(Self.quotaTSV)
            QUOTA
            """)
        let windows = try await AntigravityCLI.readQuota(locate: { binary.path }, environment: {
            AntigravityCLI.commandEnvironment(["CWD_FILE": cwdFile.path], systemProxy: [
                "HTTPEnable": 1, "HTTPProxy": "proxy.test", "HTTPPort": 8080
            ])
        })
        XCTAssertEqual(windows?.count, 4)
        let workspace = try String(contentsOf: cwdFile, encoding: .utf8)
        XCTAssertTrue(URL(fileURLWithPath: workspace).lastPathComponent.hasPrefix("codenotch-agy-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace))
    }

    func testRunnerRejectsNonzeroExitAndExcessiveStdout() async throws {
        let temp = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        for (script, expected) in [("echo 'do not include raw output'; exit 17", AntigravityCLI.Failure.exited(status: 17)),
                                   ("exec /usr/bin/head -c 65537 /dev/zero", .outputTooLarge)] {
            let binary = try makeCLI(in: temp, script: script)
            do {
                _ = try await AntigravityCLI.readQuota(locate: { binary.path }, environment: { [:] })
                XCTFail("Expected runner failure")
            } catch {
                XCTAssertEqual(error as? AntigravityCLI.Failure, expected)
                XCTAssertFalse(error.localizedDescription.contains("do not include raw output"))
            }
        }
    }

    func testRunnerDeadlineThrowsTimedOut() async throws {
        let temp = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let binary = try makeCLI(in: temp, script: "exec /bin/sleep 5")
        do {
            _ = try await AntigravityCLI.readQuota(locate: { binary.path }, environment: { [:] }, timeout: 0.15)
            XCTFail("Expected timed out")
        } catch UsageProviderError.timedOut {
            // Expected.
        }
    }

    func testCancellingAnActiveReadTerminatesTheCLI() async throws {
        let temp = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let pidFile = temp.appendingPathComponent("pid")
        let binary = try makeCLI(in: temp, script: """
            printf '%s' "$$" > "$PID_FILE"
            exec /bin/sleep 10
            """)
        let task = Task {
            try await AntigravityCLI.readQuota(locate: { binary.path }, environment: { ["PID_FILE": pidFile.path] })
        }
        defer { task.cancel() }
        var pid: pid_t?
        for _ in 0..<200 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let written = pid_t(text) {
                pid = written
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let runningPID = try XCTUnwrap(pid)
        XCTAssertEqual(kill(runningPID, 0), 0)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(kill(runningPID, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }

    private func makeCLI(in directory: URL, script: String) throws -> URL {
        let executable = directory.appendingPathComponent("agy-\(UUID())")
        try ("#!/bin/sh\n" + script + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }
}
