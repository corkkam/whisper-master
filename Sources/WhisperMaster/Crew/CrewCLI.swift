import Foundation

/// One-shot `crew` commands for the console: `budget --json`, `config get --json`,
/// `run --dry-run`, and the writes that only a person may make. Each call runs off the
/// main actor, in the project folder, with the fixed environment of `CrewRuns` and a
/// timeout. The project's runs themselves stay in `CrewRuns`.
///
/// `crew autonomy` and `crew config set` refuse a caller with no terminal. The app has
/// none, so `person: true` runs the command under `script`, which gives it a pty. Call
/// that only from a click of the person, never from voice, a tool or a model.
struct CrewCLI: Sendable {
    /// What a command printed. Its stdout and stderr share one stream, in order.
    struct Result: Equatable, Sendable {
        var status: Int32
        var text: String

        /// The JSON object that ends the output: from the last line that starts with
        /// `{`, as one line (`config`) or as indented lines (`budget`).
        var json: Data? {
            let lines = text.components(separatedBy: "\n")
            guard let start = lines.lastIndex(where: { $0.hasPrefix("{") }) else { return nil }
            for end in stride(from: lines.count, to: start, by: -1) {
                let data = Data(lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).utf8)
                if (try? JSONSerialization.jsonObject(with: data)) is [String: Any] { return data }
            }
            return nil
        }

        func decode<T: Decodable>(_ type: T.Type) -> T? {
            json.flatMap { try? JSONDecoder().decode(type, from: $0) }
        }

        /// The last `crew: ` line, which says why the kit refused.
        var refusal: String? {
            text.components(separatedBy: "\n").last { $0.hasPrefix("crew: ") }.map { String($0.dropFirst("crew: ".count)) }
        }

        /// argparse refused a flag or a choice: the installed kit is older than the app.
        var rejectsFlag: Bool {
            status == 2 && ["invalid choice", "unrecognized arguments"].contains { text.contains($0) }
        }
    }

    typealias Launcher = @Sendable (_ argv: [String], _ folder: String,
                                    _ environment: [String: String]) async -> Result

    static let script = "/usr/bin/script"
    static let timeout: TimeInterval = 15

    private let shim: URL
    private let home: URL
    private let launch: Launcher

    init(shim: URL = CrewAgents.defaultHome().appendingPathComponent("bin/crew"),
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         launch: @escaping Launcher = { await CrewCLI.runProcess($0, $1, $2) }) {
        self.shim = shim
        self.home = home
        self.launch = launch
    }

    /// Run `crew <arguments>` in `project`. The text has no control characters.
    func run(_ arguments: [String], in project: String, person: Bool = false) async -> Result {
        let environment = CrewRuns.environment(home: home, claude: ConnectedTool.locate(.claudeCode, home: home))
        let raw = await launch(Self.argv(shim: shim.path, arguments: arguments, person: person), project, environment)
        return Result(status: raw.status, text: Self.clean(raw.text))
    }

    // MARK: Pure parts

    static func argv(shim: String, arguments: [String], person: Bool) -> [String] {
        (person ? [script, "-q", "/dev/null"] : []) + [shim] + arguments
    }

    /// A pty adds `\r` and may echo other control characters. Newline and tab stay.
    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }

    // MARK: The process

    /// Both streams go to one pipe, so the lines keep their order and no pipe fills. A
    /// run under `script` gets a stdin that stays open: at end of file `script` echoes
    /// `^D` into the output. A run past `timeout` gets SIGTERM, and SIGKILL 2 s later.
    /// shortcut: the signals reach `script`, not a child it started; use a process group
    /// if a command ever hangs behind it.
    static func runProcess(_ argv: [String], _ folder: String, _ environment: [String: String],
                                       timeout: TimeInterval = CrewCLI.timeout) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: argv[0])
                process.arguments = Array(argv.dropFirst())
                process.currentDirectoryURL = URL(fileURLWithPath: folder)
                process.environment = environment
                let output = Pipe()
                let input = Pipe()
                process.standardOutput = output
                process.standardError = output
                process.standardInput = argv[0] == script ? input : FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Result(status: -1, text: "crew: \(error.localizedDescription)"))
                    return
                }
                let started = Date()
                let stopper = DispatchWorkItem {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stopper)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                stopper.cancel()
                withExtendedLifetime(input) {}
                let text = String(decoding: data, as: UTF8.self)
                if process.terminationReason == .uncaughtSignal, Date().timeIntervalSince(started) >= timeout {
                    continuation.resume(returning: Result(status: -1, text: text + "\ncrew: stopped after \(String(format: "%g", timeout)) s"))
                } else {
                    continuation.resume(returning: Result(status: process.terminationStatus, text: text))
                }
            }
        }
    }
}
