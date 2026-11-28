// What the helper does for MacPopup: its state, sent to clients whole whenever it changes, and their commands.
//
// The state, {"hooks": {…}}:
//   "protocol": 1
//   "setup": {"state": "starting" | "waiting" | "connected" | "failed", "message", "vm", "manual", "quit"}   Windows'
//            helper: vm is the Parallels VM (null in manual mode, when the user opens the helper in Windows), quit
//            whether it was quit there (from its icon), so that it won't connect again by itself, outdated whether the
//            helper connected in manual mode is of another build than the package's (to save and open again)
//   "programs": [{"pid", "name", "path", "arch", "titles", "remembered"}, …]   Windows' processes, when listed: arch
//               is x86, x64 or arm64 ("" when unknown), titles those of their visible windows, remembered whether
//               the game was hooked before (games.json)
//   "game": {"pid", "name", "path", "mode": "luna", "state", "message", "engine"}   the game hooked, if any; state
//           is injecting, elevating (Windows asks to confirm administrator rights), connected, failed (with the
//           message) or ended (it left, or was unhooked)
//   "threads": [{"key", "name", "hc", "last", "order"}, …]   the game's text threads, in the order found, with their
//              last lines; order is the thread's place in the selection, if selected
//   "hookCodes": […]   hook codes inserted for the game
// Commands, {"hooks": {"cmd": …}}:
//   {"cmd": "programs"}                       lists Windows' processes again
//   {"cmd": "hook", "pid"}                    hooks a process from the list with LunaHook (unhooking the game first)
//   {"cmd": "select", "threads": [key, …]}    the threads whose lines are sent, in that order
//   {"cmd": "hookCode", "code"}               inserts a hook code (LunaHook's H-codes), kept for the game
//   {"cmd": "unhook"}                         unhooks the game (or forgets one that failed or ended)

import Foundation

final class Hooks {
    static let protocolVersion = 1

    private let server: Server
    private let vm: VM
    private let games: Games
    private var setup = VM.Setup.starting
    private var programs: [[String: Any]] = []
    private var game: [String: Any]?
    private var luna: Luna?
    private var sendScheduled = false

    init(server: Server, vm: VM, games: Games) {
        self.server = server
        self.vm = vm
        self.games = games
        server.onCommand = { [weak self] in self?.command($0) }
        server.onConnect = { [weak self] in self?.sendState() }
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
            vm.send(["cmd": "processes"])
        case "hook":
            guard let pid = command["pid"] as? Int else { return }
            hook(pid)
        case "select":
            luna?.select(command["threads"] as? [String] ?? [])
        case "hookCode":
            luna?.insertHookCode(command["code"] as? String ?? "")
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

    private func hook(_ pid: Int) {
        guard let program = programs.first(where: { $0["pid"] as? Int == pid }) else { return }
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
        var state: [String: Any] = ["protocol": Self.protocolVersion, "programs": programs]
        var setup: [String: Any] = ["vm": vm.vm ?? NSNull(), "manual": vm.vm == nil, "quit": self.setup == .quit]
        setup["outdated"] = vm.vm == nil && vm.runningBuild.map { $0 != vm.build } == true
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
        if var game, let luna {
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
