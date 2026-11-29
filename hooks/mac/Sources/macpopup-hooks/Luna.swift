// LunaHook for a game in the VM: LunaTranslator's hooks (LunaHook, src/NativeImpl/LunaHook in HIllya51/LunaTranslator,
// GPL-3), with LunaTranslator's own DLLs from its release, run by MacPopupHooks.exe (see VM.swift): LunaHost in that
// helper, LunaHook32/64.dll loaded into the game.
//
// Every text thread LunaHook finds is listed in the state with its last line; the selected ones are sent as lines.
// Several selected threads are merged as LunaTranslator does (texthook.py, dispatchtext_multiline_delayed): their
// lines until none came for 0.1 s, in the order selected, one per line. The selection is kept in the game's entry in
// games.json (see Games.swift):
//   "threads": ["<hook code> ctx=<ctx> ctx2=<ctx2>" or "<hook code>", …], "hookCodes": ["<hook code>", …]
// with the hook codes inserted on connecting (as LunaTranslator's needinserthookcode). Removing a hook code removes its
// hooks from the game too (Windows' helper knows where LunaHost put them), and its threads, selected ones included.

import Foundation

final class Luna {
    struct Thread {
        let key: String
        let hc: String
        let name: String
        var last = ""
    }

    enum State: String {
        /// LunaHook is being loaded into the game.
        case injecting
        /// The game runs as administrator: Windows asks the user to confirm.
        case elevating
        case connected
        case failed
        /// The game left, or was unhooked.
        case ended
    }

    let pid: Int
    let path: String
    private let vm: VM
    private let games: Games
    private let changed: () -> Void
    private let emit: (String) -> Void

    private(set) var state = State.injecting
    private(set) var problem: String?
    /// The game's engine, when LunaHook recognized it.
    private(set) var engine: String?
    /// In the order they were seen.
    private(set) var threads: [Thread] = []
    private(set) var selected: [String] = []
    private(set) var hookCodes: [String] = []
    private var inserted = Set<String>()
    private var merging: [(order: Int, text: String)] = []
    private var lastOutput = Date.distantPast

    init(pid: Int, path: String, vm: VM, games: Games, changed: @escaping () -> Void, emit: @escaping (String) -> Void) {
        self.pid = pid
        self.path = path
        self.vm = vm
        self.games = games
        self.changed = changed
        self.emit = emit
        let entry = games.entry(path)
        selected = entry["threads"] as? [String] ?? []
        hookCodes = entry["hookCodes"] as? [String] ?? []
    }

    func start() {
        games.update(path) { $0["mode"] = "luna" }
        vm.send(["cmd": "luna", "pid": pid])
    }

    /// Windows' helper connected again: LunaHost there may still have the game (it then says so at once), or else
    /// it's loaded again.
    func reconnected() {
        guard state != .ended, state != .failed else { return }
        inserted = []
        vm.send(["cmd": "luna", "pid": pid])
    }

    func unhook() {
        vm.send(["cmd": "detach", "pid": pid])
    }

    /// Windows' helper was quit there: LunaHook unloaded itself from the game with it.
    func windowsQuit() {
        guard state != .ended, state != .failed else { return }
        log("pid \(pid) unhooked: MacPopupHooks was quit in Windows")
        flush()
        state = .ended
        problem = "MacPopupHooks was closed in Windows"
        changed()
    }

    func select(_ keys: [String]) {
        selected = keys
        games.update(path) {
            $0["mode"] = "luna"
            $0["threads"] = keys
        }
        merging = []
        changed()
    }

    func insertHookCode(_ code: String) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        if !hookCodes.contains(code) {
            hookCodes.append(code)
            games.update(path) { $0["hookCodes"] = hookCodes }
        }
        insertHookCodes()
        changed()
    }

    /// Forgets a hook code and removes its hook and threads from the game (and from the selection).
    func removeHookCode(_ code: String) {
        guard hookCodes.contains(code) else { return }
        hookCodes.removeAll { $0 == code }
        threads.removeAll { $0.hc == code }
        // (Its threads seen or not: "<hook code> ctx=… ctx2=…", or the code alone.)
        selected.removeAll { $0 == code || $0.hasPrefix(code + " ctx=") }
        games.update(path) {
            $0["hookCodes"] = hookCodes
            $0["threads"] = selected
        }
        inserted.remove(code)
        if state == .connected { vm.send(["cmd": "removeHookCode", "pid": pid, "code": code]) }
        changed()
    }

    private func insertHookCodes() {
        guard state == .connected else { return }
        for code in hookCodes where !inserted.contains(code) {
            inserted.insert(code)
            vm.send(["cmd": "insertHookCode", "pid": pid, "code": code])
        }
    }

    /// The position of a thread in the selection, if selected.
    func order(_ thread: Thread) -> Int? {
        selected.firstIndex { $0 == thread.key || $0 == thread.hc }
    }

    private func key(_ event: [String: Any]) -> (hc: String, full: String) {
        let hc = event["hc"] as? String ?? ""
        let tp = event["tp"] as? [Any] ?? []
        let hex = { (index: Int) in String(UInt64(tp.count > index ? tp[index] as? String ?? "" : "") ?? 0, radix: 16) }
        return (hc, "\(hc) ctx=\(hex(2)) ctx2=\(hex(3))")
    }

    /// A thread's index, adding it if new; nil for LunaHook's console and clipboard threads (pid 0) and other
    /// processes'.
    private func number(_ event: [String: Any]) -> Int? {
        guard let tp = event["tp"] as? [Any], let owner = tp.first as? Int, owner == pid else { return nil }
        let (hc, full) = key(event)
        if let index = threads.firstIndex(where: { $0.key == full }) { return index }
        threads.append(Thread(key: full, hc: hc, name: event["hn"] as? String ?? ""))
        changed()
        return threads.count - 1
    }

    private func isGame(_ event: [String: Any]) -> Bool {
        event["pid"] as? Int == pid
    }

    func handle(_ event: [String: Any]) {
        switch event["event"] as? String {
        case "injecting":
            guard isGame(event) else { return }
            state = .elevating
            changed()
        case "injected":
            guard isGame(event), state != .connected else { return }
            state = .injecting
            changed()
        case "injectFailed":
            guard isGame(event) else { return }
            state = .failed
            problem = event["reason"] as? String == "arm64"
                ? "ARM64 apps aren’t supported (LunaHook only hooks x86 and x64)"
                : "Couldn’t load LunaHook into the game"
            changed()
        case "lunaFailed":
            state = .failed
            problem = "Couldn’t load LunaHost64.dll in Windows (error \(event["error"] ?? ""))"
            changed()
        case "connect":
            guard isGame(event) else { return }
            log("LunaHook connected to pid \(pid)")
            state = .connected
            problem = nil
            insertHookCodes()
            changed()
        case "disconnect":
            guard isGame(event) else { return }
            log("pid \(pid) left")
            flush()
            state = .ended
            changed()
        case "thread":
            _ = number(event)
        case "threadRemoved":
            guard let tp = event["tp"] as? [Any], tp.first as? Int == pid else { return }
            let full = key(event).full
            guard threads.contains(where: { $0.key == full }) else { return }
            threads.removeAll { $0.key == full }
            changed()
        case "hookCodeRemoved":
            guard isGame(event) else { return }
            log("hook code removed from pid \(pid): \(event["hooks"] as? Int ?? 0) hook(s) in the game")
        case "output":
            let text = event["text"] as? String ?? ""
            guard let index = number(event) else { return }
            threads[index].last = String(text.prefix(300))
            changed()
            guard let order = order(threads[index]) else { return }
            if selected.count == 1 {
                send(text)
            } else {
                merging.append((order, text))
                lastOutput = Date()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self, Date().timeIntervalSince(lastOutput) >= 0.1 else { return }
                    flush()
                }
            }
        case "info":
            // Type 4: the engine LunaHook recognized.
            if event["type"] as? Int == 4, let name = event["text"] as? String, !name.isEmpty {
                engine = name
                changed()
            }
        default:
            break
        }
    }

    private func flush() {
        guard !merging.isEmpty else { return }
        send(merging.sorted { $0.order < $1.order }.map(\.text).joined(separator: "\n"))
        merging = []
    }

    private func send(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        emit(text)
    }
}
