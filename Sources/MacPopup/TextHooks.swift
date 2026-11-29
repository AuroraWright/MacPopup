import AppKit
import OCREngines
import Security

/// Text hooks for games (Select Hook… in the menu bar): the hooks package, a zip published on its own and imported in
/// Settings → Text Hooks (made by scripts/build-hooks.sh), holds a helper, macpopup-hooks (hooks/mac), which hooks games
/// in Parallels' Windows VM through its own helper there, or apps on this Mac with Agent's scripts (through Frida). It
/// runs only while hooking can happen: from Select Hook…
/// until nothing is hooked (Unhook, the game quit, or the panel closed without hooking).
///
/// The helper serves a WebSocket on localhost, for clients giving its token as their subprotocol: the overlay's page
/// takes the game's lines from it, as from any WebSocket (window.__macpopupHooks in overlay.js), and this connection
/// its state (TextHooks.State) and sends its commands.
@MainActor
final class TextHooks: ObservableObject {
    static let shared = TextHooks()
    /// The package's protocol this MacPopup speaks (its manifest's "protocol", Hooks.protocolVersion in hooks/mac): how
    /// it and the helper work together, raised when a package and a MacPopup of different builds no longer can.
    static let protocolVersion = 1

    struct Manifest {
        var version: String
        var lunaTranslator: String
        /// Why it can't be used by this MacPopup (another protocol), if it can't.
        var problem: String?
    }

    /// Agent's scripts as downloaded: the repository's commit, and when it was made.
    struct Scripts: Codable {
        var commit: String
        var date: Date?
    }

    /// What the helper is started for.
    enum Mode: Equatable {
        /// Games in the Parallels VM (by name or uuid; the running one when nil).
        case vm(String?)
        /// An app on this Mac, by pid, with Agent's scripts.
        case mac(pid_t)
    }

    /// What the helper is doing (see Hooks.swift in hooks/mac).
    struct State: Decodable {
        struct Setup: Decodable {
            /// starting, waiting, connected or failed.
            var state: String
            var message: String?
            var vm: String?
            /// No prlctl: the user opens the helper in Windows (from Save Windows Helper's zip).
            var manual: Bool?
            /// It was quit in Windows, so it won't connect again by itself.
            var quit: Bool?
            /// For an app on this Mac: no VM.
            var mac: Bool?
        }

        /// The app on this Mac to hook, with the script chosen for it before.
        struct MacApp: Decodable {
            var pid: Int
            var name: String
            var path: String
            var script: String?
        }

        /// One of Agent's scripts.
        struct Script: Decodable, Identifiable {
            var file: String
            var name: String
            var id: String { file }
        }

        struct Program: Decodable, Identifiable {
            var pid: Int
            var name: String
            var path: String
            /// x86, x64 or arm64, "" when unknown.
            var arch: String
            /// Its visible windows'.
            var titles: [String]
            /// Hooked before, then with that mode (luna or agent) and script.
            var remembered: Bool
            var mode: String?
            var script: String?
            var id: Int { pid }
        }

        /// A JSON value: an Agent script's option's.
        enum Value: Decodable, Equatable {
            case bool(Bool)
            case number(Double)
            case string(String)
            case strings([String])
            case null

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    self = .null
                } else if let bool = try? container.decode(Bool.self) {
                    self = .bool(bool)
                } else if let number = try? container.decode(Double.self) {
                    self = .number(number)
                } else if let string = try? container.decode(String.self) {
                    self = .string(string)
                } else {
                    self = .strings((try? container.decode([String].self)) ?? [])
                }
            }

            var string: String? {
                if case .string(let string) = self { string } else { nil }
            }

            var number: Double? {
                if case .number(let number) = self { number } else { nil }
            }

            /// As sent back in a command.
            var json: Any {
                switch self {
                case .bool(let bool): bool
                case .number(let number): number
                case .string(let string): string
                case .strings(let strings): strings
                case .null: NSNull()
                }
            }
        }

        /// An Agent script's options (libUI.js), with their values.
        struct Options: Decodable {
            struct Item: Decodable, Identifiable {
                struct Choice: Decodable {
                    var value: String
                    var label: String
                }

                var id: String
                /// checkbox, number, text, select or button.
                var type: String
                var label: String
                /// HTML.
                var help: String
                var value: Value
                var choices: [Choice]?
                var multiple: Bool
                var readOnly: Bool
            }

            var title: String
            /// HTML.
            var description: String
            var items: [Item]?
        }

        /// An Agent script's alert (ui.alert).
        struct Alert: Decodable {
            var type: String
            /// HTML.
            var message: String
            var seq: Int
        }

        struct Game: Decodable {
            var pid: Int
            var name: String
            var path: String
            var mode: String
            /// injecting (LunaHook) or attaching (Agent), elevating, connected, failed or ended.
            var state: String
            var message: String?
            var engine: String?
            /// Agent's: the script's file, whether macOS asks for Developer Tools Access, whether its Local Network access
            /// is waited for, whether a line came, whether the connection to the VM is being made again, the script's
            /// options and its last alert.
            var script: String?
            var approval: Bool?
            var network: Bool?
            var text: Bool?
            var resuming: Bool?
            var options: Options?
            var alert: Alert?
        }

        struct TextThread: Decodable, Identifiable {
            var key: String
            var name: String
            var hc: String
            var last: String
            /// Its place in the selection, if selected.
            var order: Int?
            var id: String { key }
        }

        var setup: Setup
        var mac: MacApp?
        var scripts: [Script]?
        var programs: [Program]
        var game: Game?
        var threads: [TextThread]
        var hookCodes: [String]
    }

    @Published private(set) var manifest: Manifest?
    @Published private(set) var state: State?
    /// The helper is running.
    @Published private(set) var isRunning = false
    /// Why the helper couldn't start, or stopped.
    @Published private(set) var problem: String?
    /// The package is being imported or removed.
    @Published var busy = false
    /// Agent's scripts downloaded, if they are.
    @Published private(set) var scripts: Scripts?
    @Published private(set) var scriptsUpdating = false
    /// Why the last download of the scripts failed, or that they were up to date already.
    @Published private(set) var scriptsMessage: String?
    /// The Select Hook panel is open: the helper keeps running while it is, hooked or not.
    var isPanelOpen = false {
        didSet { stopIfIdle() }
    }

    /// The state, the package or the helper changed (for the menu bar).
    var onChange: () -> Void = {}
    /// Runs JavaScript in the overlay's page.
    var evaluate: (String) -> Void = { _ in }

    private var process: Process?
    private var input: Pipe?
    private var token = ""
    private var port: UInt16?
    private var socket: URLSessionWebSocketTask?
    /// What the helper was last started for (also when that failed).
    private(set) var mode: Mode?
    /// A hook was asked for and no game is hooked yet (the helper's state comes 0.1 s after a change at the earliest):
    /// the helper isn't stopped meanwhile.
    private var hookSent = false

    private init() {
        manifest = Self.readManifest(at: Self.packageDirectory)
        scripts = Self.readScripts()
        // Hooking starts from the captured window: a game hooked is unhooked when it's cleared or another is chosen.
        capturedWindow = Self.savedCapturedWindow()
        SettingsStore.shared.observe { [weak self] _ in
            guard let self else { return }
            let window = Self.savedCapturedWindow()
            guard window != self.capturedWindow else { return }
            self.capturedWindow = window
            guard self.hookedGame != nil else { return }
            DebugLog.note("hooks: \(window == nil ? "no captured window" : "another captured window"), unhooking")
            self.unhook()
        }
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkCapturedWindow() }
        }
    }

    /// The captured window was found while a game is hooked (checkCapturedWindow).
    private var capturedWindowSeen = false
    /// Checks in a row that didn't find it.
    private var capturedWindowGone = 0

    /// A hooked game is unhooked once its captured window, found while it's hooked, is closed or hidden by its app (as
    /// a Parallels VM's window in Coherence mode) for 3 s: checked every 1.5 s, only while a game is hooked.
    private func checkCapturedWindow() {
        guard hookedGame != nil else {
            capturedWindowSeen = false
            capturedWindowGone = 0
            return
        }
        if OCRController.savedWindow() != nil {
            capturedWindowSeen = true
            capturedWindowGone = 0
            return
        }
        guard capturedWindowSeen else { return }
        capturedWindowGone += 1
        guard capturedWindowGone >= 3 else { return }
        capturedWindowSeen = false
        capturedWindowGone = 0
        DebugLog.note("hooks: the captured window closed or hidden, unhooking")
        unhook()
    }

    /// The captured window as saved in the settings (Settings → General): its app and title.
    private var capturedWindow: [String]?

    private static func savedCapturedWindow() -> [String]? {
        guard let saved = SettingsStore.shared.dictionary["ocrWindow"] as? [String: Any] else { return nil }
        return [saved["ownerName"] as? String ?? "", saved["title"] as? String ?? ""]
    }

    /// Where the package and the games' choices are kept: Application Support/MacPopup, or MACPOPUP_HOOKS_DIRECTORY
    /// (for test runs).
    private static var base: URL {
        DevelopmentEnvironment["MACPOPUP_HOOKS_DIRECTORY"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacPopup", isDirectory: true)
    }

    static var packageDirectory: URL { base.appendingPathComponent("Hooks", isDirectory: true) }
    /// games.json, the VM's token and Agent's scripts (kept when the package is replaced).
    static var dataDirectory: URL { base.appendingPathComponent("HooksData", isDirectory: true) }
    /// Agent's scripts as downloaded (the helper's default), with what they are in agent-scripts.json beside them.
    static var scriptsDirectory: URL { dataDirectory.appendingPathComponent("AgentScripts", isDirectory: true) }
    private static var scriptsFile: URL { dataDirectory.appendingPathComponent("agent-scripts.json") }
    /// Agent's scripts' repository (MIT), on GitHub.
    static let scriptsRepository = "0xDC00/scripts"
    private static var helper: URL { packageDirectory.appendingPathComponent("macpopup-hooks") }

    /// A game is hooked (or being hooked).
    var hookedGame: State.Game? {
        guard let game = state?.game, game.state != "ended", game.state != "failed" else { return nil }
        return game
    }

    // MARK: The package

    private static func readManifest(at directory: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = object["version"] as? String else { return nil }
        return Manifest(version: version, lunaTranslator: object["lunaTranslator"] as? String ?? "",
                        problem: protocolProblem(object["protocol"] as? Int ?? 0))
    }

    /// Why a package of `packageProtocol` can't be used by this MacPopup, if it can't.
    private static func protocolProblem(_ packageProtocol: Int) -> String? {
        if packageProtocol < protocolVersion {
            return "This hooks package is too old for this version of MacPopup. Import a newer package."
        }
        if packageProtocol > protocolVersion {
            return "This hooks package requires a newer version of MacPopup. Update MacPopup or import an older package."
        }
        return nil
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Replaces the package with the one in a zip, after checking it's one MacPopup can use.
    func importPackage(from archive: URL) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: Self.base, withIntermediateDirectories: true)
        let staging = Self.base.appendingPathComponent("Hooks-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try await Self.unzip(archive, to: staging)
        guard let data = try? Data(contentsOf: staging.appendingPathComponent("manifest.json")),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let packageProtocol = object["protocol"] as? Int else {
            throw Failure("This file isn’t a MacPopup hooks package.")
        }
        if let problem = Self.protocolProblem(packageProtocol) { throw Failure(problem) }
        if let problem = Self.verify(staging.appendingPathComponent("macpopup-hooks")) {
            throw Failure(problem)
        }
        stop()
        if manager.fileExists(atPath: Self.packageDirectory.path) {
            _ = try manager.replaceItemAt(Self.packageDirectory, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: Self.packageDirectory)
        }
        manifest = Self.readManifest(at: Self.packageDirectory)
        problem = nil
        onChange()
        // Agent's scripts come from their own repository, the first time with the package.
        Task { await updateScripts(onlyIfMissing: true) }
    }

    // MARK: Agent's scripts

    private static func readScripts() -> Scripts? {
        guard FileManager.default.fileExists(atPath: scriptsDirectory.path), let data = try? Data(contentsOf: scriptsFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Scripts.self, from: data)
    }

    /// Downloads the latest of Agent's scripts from their repository into scriptsDirectory, unless they're there and
    /// `onlyIfMissing` (after importing the package). The outcome is in scripts and scriptsMessage.
    func updateScripts(onlyIfMissing: Bool = false) async {
        guard !scriptsUpdating, !(onlyIfMissing && scripts != nil) else { return }
        scriptsUpdating = true
        scriptsMessage = nil
        defer { scriptsUpdating = false }
        do {
            let latest = try await Self.latestScripts()
            if latest.commit == scripts?.commit {
                scriptsMessage = "Already up to date."
                return
            }
            try await Self.downloadScripts(latest)
            scripts = latest
            DebugLog.note("hooks: Agent's scripts updated to \(latest.commit)")
            // A helper running already lists them again.
            send(["cmd": "scripts"])
        } catch {
            scriptsMessage = "Couldn’t download Agent scripts: \(error.localizedDescription)"
        }
    }

    /// Settings closed or another section shown: the last update's outcome isn't shown when it's back.
    func forgetScriptsMessage() {
        scriptsMessage = nil
    }

    /// The repository's latest commit.
    private static func latestScripts() async throws -> Scripts {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(scriptsRepository)/commits/HEAD")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let commit = object["sha"] as? String, commit.count == 40 else {
            throw Failure("GitHub returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0) while checking the latest version.")
        }
        let date = ((object["commit"] as? [String: Any])?["committer"] as? [String: Any])?["date"] as? String
        return Scripts(commit: commit, date: date.flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    /// The scripts at that commit, in place of those in scriptsDirectory.
    private static func downloadScripts(_ scripts: Scripts) async throws {
        let manager = FileManager.default
        let (download, response) = try await URLSession.shared.download(from: URL(string: "https://codeload.github.com/\(scriptsRepository)/zip/\(scripts.commit)")!)
        defer { try? manager.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure("GitHub returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0) while downloading scripts.")
        }
        try manager.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let staging = dataDirectory.appendingPathComponent("AgentScripts-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try await unzip(download, to: staging)
        // GitHub's archive has the files in a folder, <repository>-<commit>.
        let folders = try manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        guard folders.count == 1, let folder = folders.first,
              manager.fileExists(atPath: folder.appendingPathComponent("libLoader.js").path) else {
            throw Failure("The downloaded archive doesn’t contain Agent scripts.")
        }
        if manager.fileExists(atPath: scriptsDirectory.path) {
            _ = try manager.replaceItemAt(scriptsDirectory, withItemAt: folder)
        } else {
            try manager.moveItem(at: folder, to: scriptsDirectory)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(scripts).write(to: scriptsFile, options: .atomic)
    }

    func removePackage() throws {
        stop()
        if FileManager.default.fileExists(atPath: Self.packageDirectory.path) {
            try FileManager.default.removeItem(at: Self.packageDirectory)
        }
        manifest = nil
        onChange()
    }

    private static func unzip(_ archive: URL, to directory: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, directory.path]
        let errors = Pipe()
        process.standardError = errors
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: Failure("Couldn’t extract the archive" + (message.isEmpty ? "." : ": \(message)")))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    /// The helper's file as last found signed (device, inode, size, modification and change times): not checked again
    /// (0.4 s for its 66 MB) until it changes.
    private static var verifiedFile: [Int]?

    private static func fileStamp(_ url: URL) -> [Int]? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return [Int(info.st_dev), Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec,
                info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }

    /// Why the helper at `url` mustn't run, if it mustn't: it has to be signed by MacPopup's own team (any signature in
    /// an ad hoc signed development build).
    private static func verify(_ url: URL) -> String? {
        // (Taken first: a file changed during the check is checked again next time.)
        let stamp = fileStamp(url)
        if let stamp, stamp == verifiedFile { return nil }
        var code: SecStaticCode?
        guard FileManager.default.isExecutableFile(atPath: url.path),
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            return "The hooks package is missing the helper."
        }
        var requirement: SecRequirement?
        if let team = ownTeam {
            guard SecRequirementCreateWithString("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString, [], &requirement) == errSecSuccess
            else { return "Couldn’t verify the hooks package’s signature." }
        }
        guard SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
            return "The hooks package isn’t signed by MacPopup’s developer."
        }
        verifiedFile = stamp
        return nil
    }

    /// The team MacPopup is signed by (nil when ad hoc signed).
    private static let ownTeam: String? = {
        var code: SecCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              let staticCode = { () -> SecStaticCode? in
                  var staticCode: SecStaticCode?
                  return SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess ? staticCode : nil
              }(),
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    // MARK: The helper

    /// Starts the helper for games in a VM or an app on this Mac, unless it runs for that already, or a game is hooked
    /// (which is unhooked first).
    func start(_ mode: Mode) {
        if process != nil {
            guard self.mode != mode, hookedGame == nil else { return }
            stop()
        }
        // (Also when the start fails: Try Again starts it again.)
        self.mode = mode
        guard let manifest else {
            problem = "Import the hooks package in Settings → Text Hooks first."
            return
        }
        // (An older MacPopup's package, say, kept when MacPopup was updated.)
        if let problem = manifest.problem {
            self.problem = problem
            return
        }
        if let problem = Self.verify(Self.helper) {
            self.problem = problem
            return
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return }
        token = bytes.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: Self.dataDirectory, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = Self.helper
        let settings = SettingsStore.shared.dictionary
        var arguments = ["--package", Self.packageDirectory.path, "--data", Self.dataDirectory.path]
        switch mode {
        case .vm(let vm):
            arguments += vm.map { ["--vm", $0] } ?? []
            // Opened by hand in Windows (Settings → Text Hooks, or MACPOPUP_HOOKS_MANUAL=1 in test runs).
            if settings["hooksManualSetup"] as? Bool == true || DevelopmentEnvironment["MACPOPUP_HOOKS_MANUAL"] == "1" {
                arguments.append("--manual")
            }
            // For working on the Windows helper: replaced whenever it's started this way, even of the same version.
            if DevelopmentEnvironment["MACPOPUP_HOOKS_REPLACE"] == "1" {
                arguments.append("--replace")
            }
        case .mac(let pid):
            arguments += ["--mac", String(pid)]
        }
        // Agent's scripts: those downloaded unless another folder is chosen (Agent's own, say).
        let scripts = settings["hooksAgentScripts"] as? String ?? ""
        arguments += ["--scripts", scripts.isEmpty ? Self.scriptsDirectory.path : scripts]
        process.arguments = arguments
        process.environment = ["MACPOPUP_HOOKS_TOKEN": token]
        // The helper ends when this closes (also when MacPopup quits).
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        // Its log (which never has the tokens), line by line, goes to the Debug log while Settings → General → Debug is
        // on, and is dropped otherwise.
        let errors = Pipe()
        process.standardError = errors
        let lines = HelperLog()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let received = lines.add(data)
            guard !received.isEmpty else { return }
            Task { @MainActor in
                for line in received { DebugLog.note(line) }
            }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let port = (object["port"] as? NSNumber)?.uint16Value else { return }
            Task { @MainActor in self?.connect(port: port, for: process) }
        }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.ended(ended) }
        }
        do {
            try process.run()
        } catch {
            problem = "Couldn’t start the hooks helper: \(error.localizedDescription)"
            return
        }
        DebugLog.note("hooks: helper started (package \(manifest.version), \(mode))")
        self.process = process
        self.input = input
        isRunning = true
        problem = nil
        onChange()
    }

    /// The helper started again (after its setup failed).
    func restart() {
        guard let mode else { return }
        stop()
        problem = nil
        start(mode)
    }

    func stop() {
        guard let process else { return }
        DebugLog.note("hooks: helper stopped")
        input?.fileHandleForWriting.closeFile()
        // In case it doesn't end by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if process.isRunning { process.terminate() } }
        forget()
    }

    private func ended(_ ended: Process) {
        guard ended === process else { return }
        DebugLog.note("hooks: helper ended (status \(ended.terminationStatus))")
        forget()
        problem = "The hooks helper stopped unexpectedly."
    }

    /// No helper any more.
    private func forget() {
        process = nil
        hookSent = false
        input = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        port = nil
        state = nil
        isRunning = false
        evaluate("window.__macpopupHooks?.(null)")
        onChange()
    }

    /// Stops the helper when nothing needs it: the panel is closed and no game is hooked.
    private func stopIfIdle() {
        if !isPanelOpen, hookedGame == nil, !hookSent { stop() }
    }

    private func connect(port: UInt16, for process: Process) {
        guard process === self.process, let url = URL(string: "ws://127.0.0.1:\(port)") else { return }
        self.port = port
        let socket = URLSession.shared.webSocketTask(with: url, protocols: ["macpopup-hooks.\(token)"])
        self.socket = socket
        socket.resume()
        receive(socket)
        send(["cmd": "subscribe"])
        pageReady()
    }

    /// Tells the overlay's page where the lines are (again after it reloaded).
    func pageReady() {
        guard let port, let data = try? JSONSerialization.data(withJSONObject: ["url": "ws://127.0.0.1:\(port)", "protocol": "macpopup-hooks.\(token)"]),
              let json = String(data: data, encoding: .utf8) else { return }
        evaluate("window.__macpopupHooks?.(\(json))")
    }

    private func receive(_ socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, socket === self.socket else { return }
                switch result {
                case .failure:
                    // The helper ended (see ended), or this connection broke: again in a moment.
                    try? await Task.sleep(for: .seconds(1))
                    guard socket === self.socket, let port = self.port, let process = self.process else { return }
                    self.connect(port: port, for: process)
                case .success(let message):
                    if case .string(let text) = message { self.received(text) }
                    self.receive(socket)
                }
            }
        }
    }

    private func received(_ text: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let hooks = object["hooks"], let data = try? JSONSerialization.data(withJSONObject: hooks),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        let before = self.state
        self.state = state
        if hookedGame != nil { hookSent = false }
        // What the menu bar's status line shows (see AppDelegate.hooksStatus).
        let summary = { (state: State?) in
            let texts = [state?.setup.state, state?.setup.message, state?.setup.vm, state?.mac?.name, state?.game?.state,
                         state?.game?.name, state?.game?.mode, state?.game?.message]
            let flags = [state?.setup.mac, state?.game?.approval, state?.game?.network, state?.game?.resuming]
            return "\(texts)\(flags)"
        }
        if summary(before) != summary(state) {
            DebugLog.note("hooks: setup \(state.setup.state)\(state.setup.message.map { " (\($0))" } ?? ""), "
                + (state.game.map { "\($0.name) \($0.state)\($0.message.map { " (\($0))" } ?? "")" } ?? "no game"))
            onChange()
        }
        stopIfIdle()
    }

    /// Saves the Windows helper as a zip to open by hand in Windows (Parallels Standard): the package's Windows folder,
    /// with this Mac's addresses and the VM's token.
    func exportWindowsHelper(to archive: URL) async throws {
        guard let manifest else { throw Failure("Import the hooks package first.") }
        if let problem = manifest.problem ?? Self.verify(Self.helper) { throw Failure(problem) }
        try? FileManager.default.createDirectory(at: Self.dataDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = Self.helper
        process.arguments = ["--package", Self.packageDirectory.path, "--data", Self.dataDirectory.path, "--export", archive.path]
        process.environment = [:]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        .replacingOccurrences(of: "macpopup-hooks: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: Failure("Couldn’t save the Windows helper" + (message.isEmpty ? "." : ": \(message)")))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        DebugLog.note("hooks: Windows helper saved")
    }

    func send(_ command: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: ["hooks": command]),
              let json = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(json)) { _ in }
        if command["cmd"] as? String == "hook" {
            hookSent = true
            // In case no game comes (one that fails at once, say).
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.hookSent else { return }
                self.hookSent = false
                self.stopIfIdle()
            }
        }
    }

    func unhook() {
        send(["cmd": "unhook"])
    }
}

/// The helper's log as it comes: whole lines, without Agent scripts' terminal colors.
private final class HelperLog: @unchecked Sendable {
    private var pending = Data()

    /// Called on one thread at a time (a pipe's readability handler).
    func add(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let end = pending.firstIndex(of: 10) {
            let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
            pending.removeSubrange(pending.startIndex...end)
            lines.append(line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression))
        }
        return lines
    }
}
