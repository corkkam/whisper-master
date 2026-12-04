import XCTest

@testable import WhisperMaster

final class CrewCLITests: XCTestCase {
    private let shim = URL(fileURLWithPath: "/h/.crew/bin/crew")

    // MARK: argv

    func testPersonRunsUnderScriptWithAPty() {
        XCTAssertEqual(
            CrewCLI.argv(shim: shim.path, arguments: ["autonomy", "L3"], person: true),
            ["/usr/bin/script", "-q", "/dev/null", "/h/.crew/bin/crew", "autonomy", "L3"])
        XCTAssertEqual(
            CrewCLI.argv(shim: shim.path, arguments: ["budget", "--json"], person: false),
            ["/h/.crew/bin/crew", "budget", "--json"])
    }

    func testRunHandsTheLauncherTheArgvTheFolderAndTheCrewRunsEnvironment() async throws {
        let home = try CrewTestFiles.makeFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let seen = CLIBox<([String], String, [String: String])?>(nil)
        let cli = CrewCLI(shim: shim, home: home, launch: { argv, folder, environment in
            seen.value = (argv, folder, environment)
            return CrewCLI.Result(status: 0, text: "ok")
        })
        let result = await cli.run(["config", "get", "--json"], in: "/proj", person: true)
        XCTAssertEqual(result, CrewCLI.Result(status: 0, text: "ok"))
        let call = try XCTUnwrap(seen.value)
        XCTAssertEqual(Array(call.0.prefix(3)), ["/usr/bin/script", "-q", "/dev/null"])
        XCTAssertEqual(Array(call.0.suffix(3)), ["config", "get", "--json"])
        XCTAssertEqual(call.1, "/proj")
        XCTAssertEqual(call.2, CrewRuns.environment(home: home, claude: ConnectedTool.locate(.claudeCode, home: home)))
        XCTAssertNil(call.2["CLAUDE_CONFIG_DIR"])
    }

    // MARK: Output

    func testControlCharactersAreStripped() async {
        let cli = CrewCLI(shim: shim, launch: { _, _, _ in
            CrewCLI.Result(status: 0, text: "^D\u{8}x\r\n\u{1B}[0mok\ttab\r\n{\"a\":1}\r\n\u{7}")
        })
        let result = await cli.run(["x"], in: "/p")
        XCTAssertEqual(result.text, "^Dx\n[0mok\ttab\n{\"a\":1}\n")
        XCTAssertEqual(CrewCLI.clean("a\r\nb\u{0}c\u{7F}d"), "a\nbcd")
        XCTAssertEqual(result.json, Data("{\"a\":1}".utf8))
    }

    func testJSONFromOneLineAndFromIndentedLines() throws {
        let single = CrewCLI.Result(status: 0, text: "note\n{\"v\":1,\"in_flight\":false}\n")
        XCTAssertEqual(single.decode(CrewBudget.Config.self)?.inFlight, false)
        let indented = CrewCLI.Result(status: 0, text: "{\n  \"level\": \"L2\",\n  \"stop\": {\n    \"global\": true\n  }\n}\n")
        let budget = try XCTUnwrap(indented.decode(CrewBudget.self))
        XCTAssertEqual(budget.level, "L2")
        XCTAssertEqual(budget.stop?.global, true)
        // A line after the object does not hide it.
        let trailing = CrewCLI.Result(status: 0, text: "{\"level\":\"L1\"}\ncrew: done\n")
        XCTAssertEqual(trailing.decode(CrewBudget.self)?.level, "L1")
    }

    func testNoJSONGivesNil() {
        XCTAssertNil(CrewCLI.Result(status: 0, text: "").json)
        XCTAssertNil(CrewCLI.Result(status: 1, text: "crew: not a project\n").json)
        XCTAssertNil(CrewCLI.Result(status: 0, text: "{ broken\n").json)
        XCTAssertNil(CrewCLI.Result(status: 0, text: "[1,2]\n").json)
    }

    func testRefusalIsTheLastCrewLine() {
        let result = CrewCLI.Result(status: 5, text: "crew: first\nnoise\ncrew: the task cap is too low\n")
        XCTAssertEqual(result.refusal, "the task cap is too low")
        XCTAssertNil(CrewCLI.Result(status: 0, text: "fine\n").refusal)
    }

    func testAnOldKitIsRecognised() {
        let flag = "usage: crew run\ncrew: error: unrecognized arguments: --model sonnet\n"
        XCTAssertTrue(CrewCLI.Result(status: 2, text: flag).rejectsFlag)
        XCTAssertTrue(CrewCLI.Result(status: 2, text: "crew: error: argument command: invalid choice: 'config'").rejectsFlag)
        XCTAssertFalse(CrewCLI.Result(status: 1, text: flag).rejectsFlag)
        XCTAssertFalse(CrewCLI.Result(status: 2, text: "crew: error: usage").rejectsFlag)
    }

    // MARK: The real process

    func testAPersonRunHasATerminalAndOtherRunsDoNot() async throws {
        let sh = CrewCLI(shim: URL(fileURLWithPath: "/bin/sh"))
        let folder = FileManager.default.temporaryDirectory.path
        let person = await sh.run(["-c", "test -t 0"], in: folder, person: true)
        XCTAssertEqual(person.status, 0, person.text)
        let other = await sh.run(["-c", "test -t 0"], in: folder, person: false)
        XCTAssertEqual(other.status, 1, other.text)
    }

    func testAPersonRunKeepsTheExitCodeAndTheOutputOfTheCommand() async throws {
        let sh = CrewCLI(shim: URL(fileURLWithPath: "/bin/sh"))
        let result = await sh.run(["-c", "echo '{\"ok\":true}'; echo 'crew: refused' >&2; exit 7"],
                                  in: FileManager.default.temporaryDirectory.path, person: true)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.text, "{\"ok\":true}\ncrew: refused\n")
        XCTAssertEqual(result.refusal, "refused")
        XCTAssertNotNil(result.json)
    }

    func testAMissingShimGivesACrewLine() async {
        let cli = CrewCLI(shim: URL(fileURLWithPath: "/nonexistent/crew"))
        let result = await cli.run(["budget"], in: FileManager.default.temporaryDirectory.path)
        XCTAssertEqual(result.status, -1)
        XCTAssertNotNil(result.refusal)
    }

    func testARunPastTheTimeoutIsStopped() async {
        let started = Date()
        let result = await CrewCLI.runProcess(["/bin/sleep", "30"], "/tmp", [:], timeout: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(result.status, -1)
        XCTAssertNotNil(result.refusal)
    }
}

/// A value the test can set from a `@Sendable` closure.
private final class CLIBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
