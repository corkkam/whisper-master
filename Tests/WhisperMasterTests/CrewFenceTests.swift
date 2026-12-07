import XCTest

@testable import WhisperMaster

/// The fence around STOP and the login pin, as source rules. They scan `Sources/` only, with the `//` lines
/// removed, because a doc line may name what the code does not call.
final class CrewFenceTests: XCTestCase {
    private var sources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperMaster")
    }

    /// Every Swift file under `Sources/WhisperMaster`, by its path from there, with its code lines.
    private func code() throws -> [String: String] {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [String: String] = [:]
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let path = String(url.path.dropFirst(sources.path.count + 1))
            found[path] = text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }
        XCTAssertGreaterThan(found.count, 100, "the scan found the sources")
        return found
    }

    /// A pty gives a command a terminal, which is what the kit asks of a person. Only a click on the console may
    /// ask for one.
    func testOnlyTheConsoleAndTheCliAskForAPerson() throws {
        let files = Set(try code().filter { $0.value.contains("person: true") }.keys)
        XCTAssertTrue(files.isSubset(of: ["Crew/CrewCLI.swift", "Crew/CrewConsole.swift"]), "\(files)")
        XCTAssertTrue(files.contains("Crew/CrewConsole.swift"), "the scan sees the two writes")
    }

    /// The in-app lift of a STOP is defined once, in `CrewAgents`, and called once, by the console's `resume()`.
    func testOnlyTheConsoleCallsResumeAll() throws {
        let files = try code().filter { $0.value.contains("resumeAll(") }
        XCTAssertEqual(files.keys.sorted(), ["Crew/CrewAgents.swift", "Crew/CrewConsole.swift"])
        XCTAssertEqual(try XCTUnwrap(files["Crew/CrewAgents.swift"]).components(separatedBy: "resumeAll(").count - 1, 1,
                       "the definition, no call")
        XCTAssertEqual(try XCTUnwrap(files["Crew/CrewConsole.swift"]).components(separatedBy: "resumeAll(").count - 1, 1)
    }

    /// The app never writes the login pin: only `CrewPin` names the key, to read it, and no call passes it to `config set`.
    func testNoCodeSetsTheConfigDir() throws {
        let files = try code()
        XCTAssertEqual(files.filter { $0.value.contains("\"config_dir\"") }.keys.sorted(), ["Crew/CrewPin.swift"])
        for (path, text) in files { XCTAssertFalse(text.contains("\"set\", \"config_dir\""), path) }
    }

    /// The pin is read from one place: `CrewPin.read` is called by the roster and by the click, and nowhere else.
    func testThePinHasTwoReaders() throws {
        let readers = try code().filter { $0.value.contains("CrewPin.read(") }.keys.sorted()
        XCTAssertEqual(readers, ["Crew/CrewRoster.swift", "Crew/CrewRuns.swift"])
    }
}
