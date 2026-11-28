// What the helper does for MacPopup: its state, sent to clients whole whenever it changes, and their commands.
//
// The state, {"hooks": {…}}:
//   "protocol": 1
//   "setup": {"state": "starting" | "waiting" | "connected" | "failed", "message", "vm", "manual", "quit"}   Windows'
//            helper: vm is the Parallels VM (null in manual mode, when the user opens the helper in Windows), quit
//            whether it was quit there (from its icon), so that it won't connect again by itself, outdated whether the
//            helper connected in manual mode is of another build than the package's (to save and open again)
//            helper; for a game on this Mac (--mac), {"state": "connected", "mac": true}
//   "mac": {"pid", "name", "path", "script"}   the app on this Mac to hook (--mac), with the script chosen for it before
//   "scripts": [{"file", "name"}, …]   Agent's scripts in the scripts folder (not its libraries, lib*), by file name,
//              with their names as Agent shows them
//   "programs": [{"pid", "name", "path", "arch", "titles", "remembered"}, …]   Windows' processes, when listed: arch
//               is x86, x64 or arm64 ("" when unknown), titles those of their visible windows, remembered whether
//               the game was hooked before (games.json)
//   "game": {"pid", "name", "path", "mode": "luna" | "agent", "state", "message", "engine", "script", "approval",
//           "text"}   the game hooked, if any; state is injecting (LunaHook) or attaching (Agent), elevating (Windows
//           asks to confirm administrator rights), connected, failed (with the message) or ended (it left, or was
//           unhooked, maybe with a message); for Agent, the script's file, approval whether macOS is probably asking
//           for Developer Tools Access, text whether a line came
//   "threads": [{"key", "name", "hc", "last", "order"}, …]   the game's text threads, in the order found, with their
//              last lines; order is the thread's place in the selection, if selected
//   "hookCodes": […]   hook codes inserted for the game
// Commands, {"hooks": {"cmd": …}}:
//   {"cmd": "programs"}                       lists Windows' processes again
//   {"cmd": "hook", "pid"}                    hooks a process from the list with LunaHook (unhooking the game first)
//   {"cmd": "hook", "mode": "agent", "script"}   hooks the app on this Mac with an Agent script (a file of "scripts")
//   {"cmd": "scripts"}                        lists the scripts folder again
//   {"cmd": "select", "threads": [key, …]}    the threads whose lines are sent, in that order
//   {"cmd": "hookCode", "code"}               inserts a hook code (LunaHook's H-codes), kept for the game
//   {"cmd": "unhook"}                         unhooks the game (or forgets one that failed or ended)

import Foundation

final class Hooks {
    static let protocolVersion = 1

    private let server: Server
    private let vm: VM?
    private let games: Games
    /// The app on this Mac to hook (--mac), instead of games in the VM.
    private let mac: (pid: pid_t, name: String, path: String)?
    private let scriptsDirectory: String
    private var scripts: [[String: String]] = []
    private var agent: Agent?
    private var setup = VM.Setup.starting
    private var programs: [[String: Any]] = []
    private var game: [String: Any]?
    private var luna: Luna?
    private var sendScheduled = false

    init(server: Server, vm: VM?, mac: (pid: pid_t, name: String, path: String)?, scriptsDirectory: String, games: Games) {
        self.server = server
        self.vm = vm
        self.mac = mac
        self.scriptsDirectory = scriptsDirectory
        self.games = games
        scripts = Self.listScripts(in: scriptsDirectory)
        server.onCommand = { [weak self] in self?.command($0) }
        server.onConnect = { [weak self] in self?.sendState() }
        if mac != nil { setup = .connected }
        guard let vm else { return }
        vm.onSetup = { [weak self] setup in
            guard let self else { return }
            self.setup = setup
            if setup == .connected { vm.send(["cmd": "processes"]) }
            if setup == .quit { self.luna?.windowsQuit() }
            changed()
        }
        vm.onEvent = { [weak self] in self?.event($0) }
        vm.onReconnect = { [weak self] in self?.luna?.reconnected() }
    }

    private func command(_ command: [String: Any]) {
        switch command["cmd"] as? String {
        case "programs":
            vm?.send(["cmd": "processes"])
        case "scripts":
            scripts = Self.listScripts(in: scriptsDirectory)
            changed()
        case "hook" where command["mode"] as? String == "agent":
            guard let file = command["script"] as? String else { return }
            hookMac(script: file)
        case "hook":
            guard let pid = command["pid"] as? Int else { return }
            hook(pid)
        case "select":
            luna?.select(command["threads"] as? [String] ?? [])
        case "hookCode":
            luna?.insertHookCode(command["code"] as? String ?? "")
        case "unhook" where agent != nil:
            guard let agent else { return }
            if agent.state == .failed || agent.state == .ended {
                self.agent = nil
                game = nil
                changed()
            } else {
                agent.unhook()
            }
        case "unhook":
            // A game that failed or ended is forgotten (back to choosing one).
            if let luna, luna.state == .failed || luna.state == .ended {
                self.luna = nil
                game = nil
                changed()
            } else {
                luna?.unhook()
            }
        default:
            break
        }
    }

    /// Hooks the app on this Mac with the script (a file in the scripts folder), remembered for it.
    private func hookMac(script file: String) {
        guard let mac, scripts.contains(where: { $0["file"] == file }) else { return }
        if let agent, agent.state == .attaching || agent.state == .connected { agent.unhook() }
        games.update(mac.path) {
            $0["mode"] = "agent"
            $0["script"] = file
        }
        log("hooking \(mac.name) (pid \(mac.pid)) with the Agent script \(file)")
        game = ["pid": Int(mac.pid), "name": mac.name, "path": mac.path, "mode": "agent", "script": file]
        let agent = Agent(pid: mac.pid, path: mac.path, name: mac.name, script: scriptsDirectory + "/" + file,
                          scriptsDirectory: scriptsDirectory, changed: { [weak self] in self?.changed() }) { [weak self] text in
            self?.server.send(["sentence": text, "source": "agent"])
        }
        self.agent = agent
        agent.start()
        changed()
    }

    /// Agent's scripts in the folder, as Agent lists them: every .js but its libraries (lib*), named by the file's
    /// name with -, _ and . as spaces.
    static func listScripts(in folder: String) -> [[String: String]] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return files.filter { $0.hasSuffix(".js") && !$0.hasPrefix("lib") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { file in
                let name = String(file.dropLast(3)).map { "-_.".contains($0) ? " " : $0 }
                return ["file": file, "name": String(name)]
            }
    }

    private func hook(_ pid: Int) {
        guard let vm, let program = programs.first(where: { $0["pid"] as? Int == pid }) else { return }
        if let luna, luna.pid != pid, luna.state != .ended { luna.unhook() }
        let path = program["path"] as? String ?? ""
        // (A game whose path Windows doesn't give is remembered by its exe's name.)
        let key = path.isEmpty ? "name:\((program["name"] as? String ?? "").lowercased())" : path
        log("hooking \(program["name"] ?? "") (pid \(pid)) with LunaHook")
        game = ["pid": pid, "name": program["name"] ?? "", "path": path, "mode": "luna"]
        let luna = Luna(pid: pid, path: key, vm: vm, games: games, changed: { [weak self] in self?.changed() }) { [weak self] text in
            self?.server.send(["sentence": text, "source": "luna"])
        }
        self.luna = luna
        luna.start()
        changed()
    }

    private func event(_ event: [String: Any]) {
        if event["event"] as? String == "processes" {
            let remembered = games.paths
            programs = (event["processes"] as? [[String: Any]] ?? []).map { program in
                var program = program
                program["remembered"] = remembered.contains(program["path"] as? String ?? "")
                program["bits"] = nil
                return program
            }
            changed()
            return
        }
        luna?.handle(event)
    }

    /// Sends the state soon, once for changes close together.
    private func changed() {
        guard !sendScheduled else { return }
        sendScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.sendScheduled = false
            self?.sendState()
        }
    }

    private func sendState() {
        server.send(["hooks": state()])
    }

    func state() -> [String: Any] {
        var state: [String: Any] = ["protocol": Self.protocolVersion, "programs": programs, "scripts": scripts]
        var setup: [String: Any] = ["vm": vm?.vm ?? NSNull(), "manual": vm != nil && vm?.vm == nil, "quit": self.setup == .quit,
                                    "mac": mac != nil]
        if let vm {
            setup["outdated"] = vm.vm == nil && vm.runningBuild.map { $0 != vm.build } == true
        } else {
            setup["outdated"] = false
        }
        if let mac {
            state["mac"] = ["pid": Int(mac.pid), "name": mac.name, "path": mac.path,
                            "script": games.entry(mac.path)["script"] as? String ?? NSNull()]
        }
        switch self.setup {
        case .starting:
            setup["state"] = "starting"
        case .waiting(let message):
            setup["state"] = "waiting"
            setup["message"] = message
        case .quit:
            setup["state"] = "waiting"
            setup["message"] = "MacPopupHooks was quit in Windows"
        case .connected:
            setup["state"] = "connected"
        case .failed(let message):
            setup["state"] = "failed"
            setup["message"] = message
        }
        state["setup"] = setup
        if var game, let agent {
            game["state"] = agent.state.rawValue
            game["message"] = agent.problem ?? NSNull()
            game["approval"] = agent.waitingForApproval
            game["text"] = agent.hadText
            state["game"] = game
            state["threads"] = [Any]()
            state["hookCodes"] = [Any]()
        } else if var game, let luna {
            game["state"] = luna.state.rawValue
            game["message"] = luna.problem ?? NSNull()
            game["engine"] = luna.engine ?? NSNull()
            state["game"] = game
            state["threads"] = luna.threads.map { thread in
                ["key": thread.key, "name": thread.name, "hc": thread.hc, "last": thread.last, "order": luna.order(thread).map { $0 as Any } ?? NSNull()]
            }
            state["hookCodes"] = luna.hookCodes
        } else {
            state["game"] = NSNull()
            state["threads"] = [Any]()
            state["hookCodes"] = [Any]()
        }
        return state
    }
}
