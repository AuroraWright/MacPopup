// What the helper does for MacPopup: its state, sent to clients whole whenever it changes, and their commands.
//
// The state, {"hooks": {…}}:
//   "protocol": 1
//   "setup": {"state": "starting" | "waiting" | "connected" | "failed", "message", "vm", "manual", "quit"}   Windows'
//            helper: vm is the Parallels VM (null in manual mode, when the user opens the helper in Windows), quit
//            whether it was quit there (from its icon), so that it won't connect again by itself; for an app on this
//            Mac (--mac), {"state": "connected", "mac": true}
//   "mac": {"pid", "name", "path", "script"}   the app on this Mac to hook (--mac), with the script chosen for it before
//   "scripts": [{"file", "name"}, …]   Agent's scripts in the scripts folder (not its libraries, lib*, or tools, _*),
//              by file name, with their names as Agent shows them
//   "programs": [{"pid", "name", "path", "arch", "titles", "remembered", "mode", "script"}, …]   Windows' processes,
//               when listed: arch is x86, x64 or arm64 ("" when unknown), titles those of their visible windows,
//               remembered whether the game was hooked before (games.json), with that mode and script
//   "game": {"pid", "name", "path", "mode": "luna" | "agent", "state", "message", "engine", "script", "approval",
//           "network", "text", "resuming", "options", "alert"}   the game hooked, if any; state is injecting
//           (LunaHook) or attaching (Agent), elevating (Windows asks to confirm administrator rights), connected,
//           failed (with the message) or ended (it left, or was unhooked, maybe with a message); for Agent, the
//           script's file, approval whether macOS is asking for Developer Tools Access, network whether its Local
//           Network access is waited for (to reach Windows), text whether a line came, resuming whether the
//           connection to the VM is being made again, the script's options (libUI.js: {title, description, items:
//           [{id, type, label, help, value, choices, multiple, readOnly}]}) and its last alert ({type, message, seq})
//   "threads": [{"key", "name", "hc", "last", "order"}, …]   the game's text threads, in the order found, with their
//              last lines; order is the thread's place in the selection, if selected
//   "hookCodes": […]   hook codes inserted for the game
// Commands, {"hooks": {"cmd": …}}:
//   {"cmd": "subscribe"}                      sends the state to this client, now and as it changes (see Server)
//   {"cmd": "programs"}                       lists Windows' processes again
//   {"cmd": "hook", "pid"}                    hooks a process from the list with LunaHook (unhooking the game first)
//   {"cmd": "hook", "pid", "mode": "agent", "script"}   hooks it with an Agent script instead (a file of "scripts");
//                                             without pid, the app on this Mac
//   {"cmd": "option", "id", "value"}          sets an option of the Agent script (presses it, for a button)
//   {"cmd": "scripts"}                        lists the scripts folder again
//   {"cmd": "select", "threads": [key, …]}    the threads whose lines are sent, in that order
//   {"cmd": "hookCode", "code"}               inserts a hook code (LunaHook's H-codes), kept for the game
//   {"cmd": "removeHookCode", "code"}         forgets it, and removes its hook and threads from the game
//   {"cmd": "unhook"}                         unhooks the game (or forgets one that failed or ended)

import Foundation

final class Hooks {
    /// What MacPopup checks in the package's manifest (scripts/build-hooks.sh writes it there from here).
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
    /// A hook to make once the game hooked is unhooked (LunaHook and Agent conflict in one game, and LunaHook leaves its
    /// game only once it's unloaded).
    private var pendingHook: (() -> Void)?
    /// Waiting for frida-server in Windows.
    private var fridaWaiting: [(Agent.Place?) -> Void] = []
    private var sendScheduled = false

    init(server: Server, vm: VM?, mac: (pid: pid_t, name: String, path: String)?, scriptsDirectory: String, games: Games) {
        self.server = server
        self.vm = vm
        self.mac = mac
        self.scriptsDirectory = scriptsDirectory
        self.games = games
        scripts = Self.listScripts(in: scriptsDirectory)
        server.onCommand = { [weak self] in self?.command($0) }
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
        case "subscribe":
            sendState()
        case "programs":
            vm?.send(["cmd": "processes"])
        case "scripts":
            scripts = Self.listScripts(in: scriptsDirectory)
            changed()
        case "hook" where command["mode"] as? String == "agent":
            guard let file = command["script"] as? String, scripts.contains(where: { $0["file"] == file }) else { return }
            if let pid = command["pid"] as? Int {
                afterUnhooking { self.hookWithAgent(pid, script: file) }
            } else {
                afterUnhooking { self.hookMac(script: file) }
            }
        case "hook":
            guard let pid = command["pid"] as? Int else { return }
            afterUnhooking { self.hook(pid) }
        case "option":
            guard let id = command["id"] as? String else { return }
            agent?.setOption(id, command["value"] ?? NSNull())
        case "select":
            luna?.select(command["threads"] as? [String] ?? [])
        case "hookCode":
            luna?.insertHookCode(command["code"] as? String ?? "")
        case "removeHookCode":
            luna?.removeHookCode(command["code"] as? String ?? "")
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

    /// A hook in place, or being made.
    private var isHooked: Bool {
        if let luna, luna.state != .ended, luna.state != .failed { return true }
        if let agent, agent.state == .attaching || agent.state == .connected { return true }
        return false
    }

    /// Does `hook` now, or once the game hooked is unhooked.
    private func afterUnhooking(_ hook: @escaping () -> Void) {
        guard isHooked else {
            pendingHook = nil
            hook()
            return
        }
        pendingHook = hook
        if let luna, luna.state != .ended, luna.state != .failed { luna.unhook() }
        if let agent, agent.state == .attaching || agent.state == .connected { agent.unhook() }
    }

    /// Hooks the app on this Mac with the script (a file in the scripts folder), remembered for it.
    private func hookMac(script file: String) {
        guard let mac else { return }
        makeAgent(pid: mac.pid, name: mac.name, path: mac.path, script: file).start(in: .mac)
    }

    /// Hooks a Windows program with the script, through frida-server in Windows (started by its helper, if it isn't).
    private func hookWithAgent(_ pid: Int, script file: String) {
        guard let vm, let program = programs.first(where: { $0["pid"] as? Int == pid }) else { return }
        let agent = makeAgent(pid: pid_t(pid), name: program["name"] as? String ?? "", path: Self.key(program), script: file)
        game?["path"] = program["path"] as? String ?? ""
        fridaWaiting.append { [weak agent] place in
            guard let agent, !agent.isUnhooked else { return }
            if let place {
                agent.start(in: place, restarted: true)
            } else {
                agent.fail("Couldn’t start frida-server in Windows")
            }
        }
        // A fresh frida-server: one kept running would keep the scripts of sessions this side couldn't end (unhooked
        // while Windows was frozen, or this helper ended meanwhile) in their games for an hour, with their hooks, which
        // the same script can't find again. (Only one game is hooked at a time: no other session to lose.)
        vm.send(["cmd": "frida", "fresh": true])
    }

    /// Ends the game's Agent session before this helper ends (MacPopup closed its stdin), waiting up to 1.5 s, so the
    /// VM's frida-server doesn't keep it.
    func endSession() {
        agent?.detachNow(within: 1.5)
    }

    private func makeAgent(pid: pid_t, name: String, path: String, script file: String) -> Agent {
        games.update(path) {
            $0["mode"] = "agent"
            $0["script"] = file
        }
        log("hooking \(name) (pid \(pid)) with the Agent script \(file)")
        game = ["pid": Int(pid), "name": name, "path": path, "mode": "agent", "script": file]
        let agent = Agent(pid: pid, path: path, name: name, script: file, scriptsDirectory: scriptsDirectory, games: games,
                          changed: { [weak self] in self?.changed() }) { [weak self] text in
            self?.server.send(["sentence": text, "source": "agent"])
        }
        self.agent = agent
        luna = nil
        changed()
        return agent
    }

    /// A Windows program's key in games.json: its exe's path (or its name, when Windows doesn't give the path).
    private static func key(_ program: [String: Any]) -> String {
        let path = program["path"] as? String ?? ""
        return path.isEmpty ? "name:\((program["name"] as? String ?? "").lowercased())" : path
    }

    /// Agent's scripts in the folder, as Agent lists them: every .js but its libraries (lib*) and its own tools (_*,
    /// such as _ExecutionWatch.js, which asks for a D-CODE in Agent's prompts), named by the file's name with -, _ and .
    /// as spaces.
    static func listScripts(in folder: String) -> [[String: String]] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return files.filter { $0.hasSuffix(".js") && !$0.hasPrefix("lib") && !$0.hasPrefix("_") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { file in
                let name = String(file.dropLast(3)).map { "-_.".contains($0) ? " " : $0 }
                return ["file": file, "name": String(name)]
            }
    }

    private func hook(_ pid: Int) {
        guard let vm, let program = programs.first(where: { $0["pid"] as? Int == pid }) else { return }
        let path = program["path"] as? String ?? ""
        let key = Self.key(program)
        log("hooking \(program["name"] ?? "") (pid \(pid)) with LunaHook")
        game = ["pid": pid, "name": program["name"] ?? "", "path": path, "mode": "luna"]
        let luna = Luna(pid: pid, path: key, vm: vm, games: games, changed: { [weak self] in self?.changed() }) { [weak self] text in
            self?.server.send(["sentence": text, "source": "luna"])
        }
        self.luna = luna
        agent = nil
        luna.start()
        changed()
    }

    private func event(_ event: [String: Any]) {
        switch event["event"] as? String {
        case "processes":
            programs = (event["processes"] as? [[String: Any]] ?? []).map { program in
                var program = program
                program["bits"] = nil
                return program
            }
            changed()
            return
        case "frida", "fridaFailed":
            var place: Agent.Place?
            if let vm, let address = event["address"] as? String, let port = event["port"] as? Int {
                place = .vm(address: address, port: port, token: vm.token)
            } else {
                log("frida-server didn't start in Windows (error \(event["error"] ?? "?"))")
            }
            let waiting = fridaWaiting
            fridaWaiting = []
            waiting.forEach { $0(place) }
            return
        default:
            break
        }
        luna?.handle(event)
    }

    /// Sends the state soon, once for changes close together.
    private func changed() {
        if let pendingHook, !isHooked {
            self.pendingHook = nil
            pendingHook()
        }
        guard !sendScheduled else { return }
        sendScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.sendScheduled = false
            self?.sendState()
        }
    }

    private func sendState() {
        server.send(["hooks": state()], subscribersOnly: true)
    }

    func state() -> [String: Any] {
        // What games.json has for each program, as it is now (a game hooked since in another mode, say).
        let entries = games.all()
        let listed = programs.map { program in
            var program = program
            let key = Self.key(program)
            let entry = entries[key] as? [String: Any] ?? [:]
            program["remembered"] = entries[key] != nil
            program["mode"] = entry["mode"] ?? NSNull()
            program["script"] = entry["script"] ?? NSNull()
            return program
        }
        var state: [String: Any] = ["protocol": Self.protocolVersion, "programs": listed, "scripts": scripts]
        var setup: [String: Any] = ["vm": vm?.vm ?? NSNull(), "manual": vm != nil && vm?.vm == nil, "quit": self.setup == .quit,
                                    "mac": mac != nil]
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
            setup["message"] = "MacPopupHooks was closed in Windows"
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
            game["network"] = agent.waitingForNetwork
            game["text"] = agent.hadText
            game["resuming"] = agent.resuming
            game["options"] = agent.options ?? NSNull()
            game["alert"] = agent.alert ?? NSNull()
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
