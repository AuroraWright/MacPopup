// Agent mode: an Agent script (0xDC00/scripts) running in a game through frida-core, as Agent runs it: its loader,
// libLoader.js(.qjs) from the scripts folder, in Frida's QuickJS runtime, which asks this side for what Agent's
// bundle.js answers (initSharedFunction: the script's path, the scripts folder, reading files) and sends the game's text
// as {cmd: "copy"}. Host code (Agent's evalJs) is never run.
//
// The game runs on this Mac or in the Parallels VM, through the frida-server that MacPopupHooks.exe starts there (with
// the VM's token). Sessions with it outlive a lost connection for an hour (the VM frozen by Game Pause: Frida drops it
// after about 40 s), and are resumed, with the script in place, once the VM is back.
//
// On this Mac, attaching needs macOS's Developer Tools Access (an administrator's approval, which lasts 10 hours and is
// shared): while macOS asks, the attach waits. Reaching the VM needs macOS's Local Network access, which it asks for the
// first time (Frida's connection fails at once meanwhile, "no route to host"): that's waited for too. Apps under Rosetta can't be attached to (Frida 16.7.19: "Process is
// dead"), nor protected ones (hardened runtime, System Integrity Protection): both are said as such.
//
// A script's options (libUI.js, when it opens its page with ui.open()) are read through its RPC exports (title,
// description, storage, options, changed), shown by MacPopup and set from there; their values are kept per game
// (games.json's "options", unless the script keeps none or an option is ephemeral) and given back to the script when it
// opens its page again.

import AppKit
import CFrida
import Foundation
import Network
import Security

final class Agent {
    enum State: String {
        /// The attach is under way (macOS may be asking for Developer Tools Access).
        case attaching
        /// The script is loaded.
        case connected
        case failed
        /// The game left, or was unhooked.
        case ended
    }

    /// Where the game runs: this Mac, or the VM's frida-server (its address, port and token).
    enum Place {
        case mac
        case vm(address: String, port: Int, token: String)
    }

    let pid: pid_t
    /// The game's key in games.json: its executable's path.
    let path: String
    let name: String
    /// The script's file, in the scripts folder.
    let file: String
    let scriptsDirectory: String
    private(set) var state = State.attaching
    private(set) var problem: String?
    /// macOS is asking for Developer Tools Access (it wasn't approved when the attach started).
    private(set) var waitingForApproval = false
    /// macOS keeps MacPopup off the local network, so Windows can't be reached: it's asking, or the access is off.
    private(set) var waitingForNetwork = false
    /// A line came.
    private(set) var hadText = false
    /// The connection to the VM's frida-server was lost: the session is being resumed.
    private(set) var resuming = false

    private let games: Games
    private let changed: () -> Void
    private let emit: (String) -> Void
    /// Frida's sync calls, which can block (the attach, while macOS asks).
    private let queue = DispatchQueue(label: "macpopup-hooks.agent")
    private var place = Place.mac
    private var session: OpaquePointer?
    private var fridaScript: OpaquePointer?
    private var unhooked = false
    private var script: String { scriptsDirectory + "/" + file }
    private var isRemote: Bool {
        if case .vm = place { return true }
        return false
    }

    /// On the main queue: changed when the state did, emit with each line.
    init(pid: pid_t, path: String, name: String, script file: String, scriptsDirectory: String, games: Games,
         changed: @escaping () -> Void, emit: @escaping (String) -> Void) {
        self.pid = pid
        self.path = path
        self.name = name
        self.file = file
        self.scriptsDirectory = scriptsDirectory
        self.games = games
        self.changed = changed
        self.emit = emit
    }

    /// restarted: frida-server was started again (its device, if made before, is gone).
    func start(in place: Place, restarted: Bool = false) {
        self.place = place
        if case .mac = place {
            if Self.isTranslated(pid) {
                fail("\(name) is running under Rosetta (Intel) and can’t be hooked. Reopen it without Rosetta if it has a native version.")
                return
            }
            // macOS asks for an administrator's approval first, unless given in the last 10 hours.
            waitingForApproval = !Self.debuggingApproved()
        }
        queue.async { [self] in
            if case let .vm(address, port, _) = place, !waitForLocalNetwork(address, port) {
                DispatchQueue.main.async {
                    self.fail("Local Network access is disabled for MacPopup. Enable it in System Settings → Privacy & Security → Local Network, then try again.")
                }
                return
            }
            if restarted { Self.forgetDevice(for: place) }
            guard let device = Self.device(for: place) else {
                DispatchQueue.main.async {
                    self.fail(self.isRemote ? "Couldn’t connect to frida-server in Windows" : "Couldn’t start Frida on this Mac")
                }
                return
            }
            let sessionOptions = frida_session_options_new()
            defer { g_object_unref(UnsafeMutableRawPointer(sessionOptions)) }
            if isRemote { frida_session_options_set_persist_timeout(sessionOptions, Self.persistSeconds) }
            // While macOS asks, Frida's attach times out now and then: tried again for 5 minutes.
            let started = Date()
            var session: OpaquePointer?
            var failure: (code: Int32, message: String)?
            repeat {
                var error: UnsafeMutablePointer<GError>?
                session = frida_device_attach_sync(device, guint(pid), sessionOptions, nil, &error)
                failure = error.map { (Int32($0.pointee.code), String(cString: $0.pointee.message)) }
                if let error { g_error_free(error) }
            } while session == nil && failure?.code == Int32(FRIDA_ERROR_TIMED_OUT.rawValue) && !isRemote
                && Date().timeIntervalSince(started) < 300 && !unhooked
            guard let session else {
                let (code, message) = failure ?? (0, "")
                log("attaching to \(name) (pid \(pid)) failed: \(message) (code \(code))")
                // (frida-server may have been restarted with Windows' helper: connected again next time.)
                if isRemote { Self.forgetDevice(for: place) }
                DispatchQueue.main.async { self.fail(self.attachProblem(code: code, message: message)) }
                return
            }
            self.session = session
            // The signals' context: this Agent, kept until the session is detached for good (always its last signal).
            let context = Unmanaged.passRetained(self).toOpaque()
            g_signal_connect_data(UnsafeMutableRawPointer(session), "detached", unsafeBitCast(Self.detached, to: GCallback.self),
                                  context, nil, GConnectFlags(rawValue: 0))
            let problem = unhooked ? nil : loadScript(session, context: context)
            DispatchQueue.main.async {
                if let problem {
                    self.fail(problem)
                    return
                }
                guard self.state == .attaching else { return }
                log("Agent script \(self.file) loaded in \(self.name) (pid \(self.pid))")
                self.state = .connected
                self.waitingForApproval = false
                self.waitingForNetwork = false
                self.changed()
            }
            // Unhooked meanwhile, or the script didn't load: detached, which ends it (after the problem, on the main
            // queue).
            if unhooked || problem != nil { frida_session_detach_sync(session, nil, nil) }
        }
    }

    /// Creates and loads Agent's loader in the session; a problem, if any.
    private func loadScript(_ session: OpaquePointer, context: UnsafeMutableRawPointer) -> String? {
        let options = frida_script_options_new()
        defer { g_object_unref(UnsafeMutableRawPointer(options)) }
        frida_script_options_set_name(options, "agent")
        frida_script_options_set_runtime(options, FRIDA_SCRIPT_RUNTIME_QJS)
        let loader = scriptsDirectory + "/libLoader.js"
        var error: UnsafeMutablePointer<GError>?
        var created: OpaquePointer?
        // QuickJS bytecode when there is (as Agent uses), else the source.
        if let bytes = FileManager.default.contents(atPath: loader + ".qjs") {
            let gbytes = bytes.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
            created = frida_session_create_script_from_bytes_sync(session, gbytes, options, nil, &error)
            g_bytes_unref(gbytes)
        } else if let source = try? String(contentsOfFile: loader, encoding: .utf8) {
            created = frida_session_create_script_sync(session, source + " //@ sourceURL=file:///\(loader)", options, nil, &error)
        } else {
            return "The scripts folder is missing libLoader.js (Agent loader)"
        }
        if let error {
            defer { g_error_free(error) }
            return "Couldn’t start Agent loader: \(String(cString: error.pointee.message))"
        }
        fridaScript = created
        g_signal_connect_data(UnsafeMutableRawPointer(created), "message", unsafeBitCast(Self.message, to: GCallback.self),
                              context, nil, GConnectFlags(rawValue: 0))
        frida_script_load_sync(created, nil, &error)
        if let error {
            defer { g_error_free(error) }
            return "Couldn’t load the script: \(String(cString: error.pointee.message))"
        }
        return nil
    }

    func unhook() {
        unhooked = true
        queue.async { [self] in
            guard let session else {
                // Not attached (nor attaching: that ends on the queue first), so it just ends.
                DispatchQueue.main.async {
                    guard self.state == .attaching else { return }
                    self.state = .ended
                    self.waitingForApproval = false
                    self.changed()
                }
                return
            }
            frida_session_detach_sync(session, nil, nil)
        }
    }

    /// Detaches at once (for this helper's end), waiting up to that long.
    func detachNow(within seconds: Double) {
        unhooked = true
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            if let session { frida_session_detach_sync(session, nil, nil) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + seconds)
    }

    var isUnhooked: Bool { unhooked }

    func fail(_ message: String) {
        guard state != .ended else { return }
        state = .failed
        problem = message
        waitingForApproval = false
        waitingForNetwork = false
        changed()
    }

    private func attachProblem(code: Int32, message: String) -> String {
        if case .vm = place {
            switch code {
            case Int32(FRIDA_ERROR_PROCESS_NOT_FOUND.rawValue): return "\(name) is no longer running"
            case Int32(FRIDA_ERROR_PERMISSION_DENIED.rawValue):
                return "\(name) is running as administrator and can’t be hooked with Agent (frida-server runs without administrator privileges)."
            default: return "Couldn’t hook \(name): \(message)"
            }
        }
        if !Self.isRunning(pid) { return "\(name) is no longer running" }
        if Self.isTranslated(pid) {
            return "\(name) is running under Rosetta (Intel) and can’t be hooked. Reopen it without Rosetta if it has a native version."
        }
        switch code {
        case Int32(FRIDA_ERROR_PERMISSION_DENIED.rawValue), Int32(FRIDA_ERROR_NOT_SUPPORTED.rawValue):
            return "macOS blocked MacPopup from hooking \(name) because the app is protected (hardened runtime or system app)."
        case Int32(FRIDA_ERROR_TIMED_OUT.rawValue):
            return "Timed out waiting to hook \(name): Developer Tools Access wasn’t approved in macOS."
        default:
            return "Couldn’t hook \(name): \(message)"
        }
    }

    // MARK: Local Network access

    /// Waits (on the queue) while macOS keeps MacPopup off the local network, for up to 5 minutes: the path of a
    /// connection of Network's to frida-server says so at once, and changes when the access is given (Frida's connection
    /// would fail meanwhile). False if it wasn't given, or the game was unhooked meanwhile. The connection isn't waited
    /// for: Frida says what else stops it.
    private func waitForLocalNetwork(_ address: String, _ port: Int) -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return true }
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: .tcp)
        let networkQueue = DispatchQueue(label: "macpopup-hooks.agent.network")
        let settled = DispatchSemaphore(value: 0)
        var denied = false
        connection.pathUpdateHandler = { [weak self] path in
            guard path.unsatisfiedReason == .localNetworkDenied else {
                denied = false
                settled.signal()
                return
            }
            guard !denied else { return }
            denied = true
            log("waiting for Local Network access, to reach \(address)")
            DispatchQueue.main.async {
                guard let self, self.state == .attaching else { return }
                self.waitingForNetwork = true
                self.changed()
            }
        }
        connection.stateUpdateHandler = { state in
            if case .failed = state { settled.signal() }
        }
        connection.start(queue: networkQueue)
        defer { connection.cancel() }
        let started = Date()
        while settled.wait(timeout: .now() + 1) == .timedOut, Date().timeIntervalSince(started) < 300 {
            if unhooked { return false }
        }
        return !networkQueue.sync { denied }
    }

    // MARK: Losing the VM

    /// How long sessions with the VM's frida-server survive a lost connection.
    private static let persistSeconds: guint = 3600

    /// Resumes the session until it's back, or for persistSeconds (on the queue).
    private func resume() {
        let started = Date()
        while !unhooked, let session {
            var error: UnsafeMutablePointer<GError>?
            frida_session_resume_sync(session, nil, &error)
            guard let error else {
                log("resumed the session with \(name) after \(Int(Date().timeIntervalSince(started))) s")
                DispatchQueue.main.async {
                    self.resuming = false
                    self.changed()
                }
                return
            }
            let message = String(cString: error.pointee.message)
            g_error_free(error)
            if Date().timeIntervalSince(started) > Double(Self.persistSeconds) {
                log("couldn't resume the session with \(name): \(message)")
                DispatchQueue.main.async {
                    self.resuming = false
                    self.fail("Disconnected from \(self.name): Windows was unavailable for over an hour")
                }
                return
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    // MARK: Frida's signals (on Frida's thread)

    private static let detached: @convention(c) (OpaquePointer?, FridaSessionDetachReason, OpaquePointer?, gpointer?) -> Void = { _, reason, _, context in
        guard let context else { return }
        let unmanaged = Unmanaged<Agent>.fromOpaque(context)
        let agent = unmanaged.takeUnretainedValue()
        // The connection to the VM lost (frozen, say): the session waits to be resumed, and signals again.
        if reason == FRIDA_SESSION_DETACH_REASON_CONNECTION_TERMINATED, agent.isRemote, !agent.unhooked {
            log("the connection to frida-server was lost: resuming the session with \(agent.name) once it's back")
            DispatchQueue.main.async {
                agent.resuming = true
                agent.changed()
            }
            agent.queue.async { agent.resume() }
            return
        }
        unmanaged.release()
        DispatchQueue.main.async {
            log("Agent detached from \(agent.name) (reason \(reason.rawValue))")
            agent.resuming = false
            guard agent.state != .failed else { return }
            agent.state = .ended
            agent.waitingForApproval = false
            agent.waitingForNetwork = false
            if reason != FRIDA_SESSION_DETACH_REASON_APPLICATION_REQUESTED, reason != FRIDA_SESSION_DETACH_REASON_PROCESS_TERMINATED {
                agent.problem = "Lost connection to \(agent.name) (reason \(reason.rawValue))"
            }
            agent.changed()
        }
    }

    private static let message: @convention(c) (OpaquePointer?, UnsafePointer<gchar>?, OpaquePointer?, gpointer?) -> Void = { _, message, bytes, context in
        guard let context, let message else { return }
        let agent = Unmanaged<Agent>.fromOpaque(context).takeUnretainedValue()
        var data: Data?
        if let bytes {
            var size: gsize = 0
            if let pointer = g_bytes_get_data(bytes, &size) { data = Data(bytes: pointer, count: Int(size)) }
        }
        agent.handle(String(cString: message), data)
    }

    /// A message from the loader (on Frida's thread).
    private func handle(_ message: String, _ data: Data?) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any] else { return }
        switch object["type"] as? String {
        case "log":
            log("[script] \(object["payload"] as? String ?? "")")
            return
        case "error":
            log("[script error] \(object["stack"] as? String ?? object["description"] as? String ?? message)")
            return
        default:
            break
        }
        // An answer to an RPC call (["frida:rpc", id, "ok" | "error", value]).
        if let reply = object["payload"] as? [Any], reply.first as? String == "frida:rpc" {
            DispatchQueue.main.async { self.rpcReply(reply) }
            return
        }
        guard let payload = object["payload"] as? [String: Any] else { return }
        let key = payload["key"]
        switch payload["cmd"] as? String {
        case "copy":
            guard let text = payload["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            DispatchQueue.main.async {
                if !self.hadText {
                    self.hadText = true
                    self.changed()
                }
                self.emit(text)
            }
        case "eval":
            switch shared(payload["func"] as? String ?? "", payload["args"] as? [Any] ?? []) {
            case .bytes(let bytes):
                post(["type": key as Any], data: bytes)
            case .value(let value):
                post(["type": key as Any, "result": value ?? NSNull()])
            }
        case "rpc_invoke", "prompt", "localStorage_getItem", "localStorage_key":
            post(["type": key as Any, "result": NSNull()])
        case "localStorage_length":
            post(["type": key as Any, "result": 0])
        case "localStorage_keys":
            post(["type": key as Any, "result": [Any]()])
        case "detach":
            log("the script asked to detach")
            unhook()
        case "loadHtml":
            // libUI's ui.open(): its options are shown.
            DispatchQueue.main.async { self.readOptions() }
        case "rpc_send":
            let function = payload["func"] as? String ?? ""
            let args = payload["args"] as? [Any] ?? []
            DispatchQueue.main.async { self.scriptSent(function, args) }
        case "localStorage_global", "localStorage_setItem", "localStorage_removeItem", "localStorage_clear":
            break
        default:
            // As Agent: an answer for anything else that waits for one.
            if key != nil { post(["type": key as Any]) }
        }
    }

    private func post(_ object: Any, data: Data? = nil) {
        guard let fridaScript, let json = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: json, encoding: .utf8) else { return }
        if let data {
            let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
            frida_script_post(fridaScript, string, bytes)
            g_bytes_unref(bytes)
        } else {
            frida_script_post(fridaScript, string, nil)
        }
    }

    // MARK: RPC (Frida's: ["frida:rpc", id, "call", method, args], on the main queue)

    private var rpcNext = 1
    private var rpcPending: [Int: (Bool, Any?) -> Void] = [:]

    private func rpcCall(_ method: String, _ args: [Any] = [], done: @escaping (Bool, Any?) -> Void = { _, _ in }) {
        let id = rpcNext
        rpcNext += 1
        rpcPending[id] = done
        post(["frida:rpc", id, "call", method, args])
    }

    private func rpcReply(_ reply: [Any]) {
        guard reply.count >= 3, let id = reply[1] as? Int, let done = rpcPending.removeValue(forKey: id) else { return }
        done(reply[2] as? String == "ok", reply.count > 3 ? reply[3] : nil)
    }

    // MARK: Options (libUI.js, on the main queue)

    /// The script's options, once it opened its page: {title, description, items: [{id, type, label, help, value,
    /// choices: [{value, label}], multiple, readOnly}]} (for the state).
    private(set) var options: [String: Any]?
    /// The script's last alert (ui.alert): {type, message, seq}.
    private(set) var alert: [String: Any]?
    private var definitions: [[String: Any]] = []
    private var values: [String: Any] = [:]
    private var storageEnabled = true

    private func readOptions() {
        rpcCall("title") { _, title in
            self.rpcCall("description") { _, description in
                self.rpcCall("storage") { _, storage in
                    self.rpcCall("options") { ok, options in
                        guard ok, let options = options as? [[String: Any]] else { return }
                        self.received(title as? String ?? "", description as? String ?? "", storage as? [String: Any], options)
                    }
                }
            }
        }
    }

    private func received(_ title: String, _ description: String, _ storage: [String: Any]?, _ definitions: [[String: Any]]) {
        self.definitions = definitions
        storageEnabled = storage?["enabled"] as? Bool ?? true
        // The defaults, as libUI sets them, then the saved values (given to the script, as Agent's page does).
        values = [:]
        for option in definitions {
            guard let id = option["id"] as? String else { continue }
            values[id] = Self.defaultValue(option)
        }
        let saved = storageEnabled ? games.entry(path)["options"] as? [String: Any] ?? [:] : [:]
        for option in definitions {
            guard let id = option["id"] as? String, let value = saved[id], option["type"] as? String != "button",
                  option["ephemeral"] as? Bool != true, !Self.same(value, values[id] ?? NSNull()) else { continue }
            values[id] = value
            rpcCall("changed", [id, value])
        }
        log("the script's options: \(definitions.compactMap { $0["id"] as? String }.joined(separator: ", "))")
        options = ["title": title, "description": description]
        updateOptions()
    }

    /// The options for the state, with their values.
    private func updateOptions() {
        guard var options else { return }
        options["items"] = definitions.compactMap { option -> [String: Any]? in
            guard let id = option["id"] as? String, let type = option["type"] as? String else { return nil }
            var item: [String: Any] = ["id": id, "type": type, "label": option["label"] as? String ?? id,
                                       "help": option["help"] as? String ?? "", "value": values[id] ?? NSNull(),
                                       "multiple": option["multiple"] as? Bool ?? false, "readOnly": option["readOnly"] as? Bool ?? false]
            if let choices = option["options"] as? [[String: Any]] {
                item["choices"] = choices.map { choice -> [String: Any] in
                    let value = Self.describe(choice["value"] ?? "")
                    return ["value": value, "label": choice["text"] as? String ?? value]
                }
                // As text, like the choices (numbers, say); see setOption.
                if let value = values[id], !(value is NSNull) {
                    item["value"] = (value as? [Any]).map { $0.map { Self.describe($0) } } ?? Self.describe(value)
                }
            }
            return item
        }
        self.options = options
        changed()
    }

    /// An option set in MacPopup (a button pressed, for a button).
    func setOption(_ id: String, _ value: Any) {
        guard let option = definitions.first(where: { $0["id"] as? String == id }), option["readOnly"] as? Bool != true else { return }
        let isButton = option["type"] as? String == "button"
        var value = isButton ? NSNull() : value
        // A select's choices come back as text: as the script has them.
        if let choices = option["options"] as? [[String: Any]] {
            let original = { (text: Any) -> Any in
                choices.first { Self.describe($0["value"] ?? "") == text as? String }?["value"] ?? text
            }
            value = (value as? [Any]).map { $0.map(original) } ?? original(value)
        }
        rpcCall("changed", [id, value]) { ok, error in
            if !ok { log("setting the option \(id) failed: \(error ?? "")") }
        }
        guard !isButton else { return }
        store(id, value, option)
    }

    /// From libUI.js: an option the script set itself, or an alert.
    private func scriptSent(_ function: String, _ args: [Any]) {
        switch function {
        case "changed":
            guard args.count >= 2, let id = args[0] as? String,
                  let option = definitions.first(where: { $0["id"] as? String == id }) else { return }
            store(id, args[1], option)
        case "alert":
            let seq = (alert?["seq"] as? Int ?? 0) + 1
            alert = ["type": args.first.map { Self.describe($0) } ?? "info", "message": args.count > 1 ? Self.describe(args[1]) : "",
                     "seq": seq]
            changed()
        default:
            break
        }
    }

    private func store(_ id: String, _ value: Any, _ option: [String: Any]) {
        values[id] = value
        if storageEnabled, option["ephemeral"] as? Bool != true {
            games.update(path) { entry in
                var saved = entry["options"] as? [String: Any] ?? [:]
                saved[id] = value
                entry["options"] = saved
            }
        }
        updateOptions()
    }

    /// libUI's default for an option.
    private static func defaultValue(_ option: [String: Any]) -> Any {
        let type = option["type"] as? String
        if type == "select", let choices = option["options"] as? [[String: Any]], let first = choices.first {
            if option["multiple"] as? Bool == true {
                return choices.filter { $0["selected"] as? Bool == true }.map { $0["value"] ?? "" }
            }
            return option["defaultValue"] ?? first["value"] ?? ""
        }
        if let value = option["defaultValue"] { return value }
        switch type {
        case "checkbox": return false
        case "text": return ""
        case "number": return 0
        default: return NSNull()
        }
    }

    private static func same(_ a: Any, _ b: Any) -> Bool {
        describe(a) == describe(b)
    }

    private static func describe(_ value: Any) -> String {
        if let string = value as? String { return string }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(value)"
    }

    // MARK: Frida's devices

    private static let manager = frida_device_manager_new()
    private static var localDevice: OpaquePointer?
    private static var remoteDevices: [String: OpaquePointer] = [:]

    /// This Mac's device, or the VM's frida-server, made once (on the queue).
    private static func device(for place: Place) -> OpaquePointer? {
        var error: UnsafeMutablePointer<GError>?
        defer {
            if let error {
                log("Frida's device: \(String(cString: error.pointee.message))")
                g_error_free(error)
            }
        }
        switch place {
        case .mac:
            if localDevice == nil {
                localDevice = frida_device_manager_get_device_by_type_sync(manager, FRIDA_DEVICE_TYPE_LOCAL, 0, nil, &error)
            }
            return localDevice
        case let .vm(address, port, token):
            let host = "\(address):\(port)"
            if let device = remoteDevices[host] { return device }
            let options = frida_remote_device_options_new()
            defer { g_object_unref(UnsafeMutableRawPointer(options)) }
            frida_remote_device_options_set_token(options, token)
            let device = frida_device_manager_add_remote_device_sync(manager, host, options, nil, &error)
            remoteDevices[host] = device
            return device
        }
    }

    private static func forgetDevice(for place: Place) {
        guard case let .vm(address, port, _) = place, remoteDevices.removeValue(forKey: "\(address):\(port)") != nil else { return }
        frida_device_manager_remove_remote_device_sync(manager, "\(address):\(port)", nil, nil)
    }

    // MARK: Agent's shared functions (initSharedFunction in Agent's bundle.js)

    private enum Reply {
        case value(Any?)
        case bytes(Data)
    }

    /// Node's path.resolve(base, path) for absolute POSIX paths.
    private func resolve(_ path: String, from base: String) -> String {
        URL(fileURLWithPath: path.hasPrefix("/") ? path : base + "/" + path).standardizedFileURL.path
    }

    /// Reading is limited to the scripts folder (where the loader and the scripts' libraries are).
    private func inScripts(_ path: String) -> Bool {
        let folder = URL(fileURLWithPath: scriptsDirectory).standardizedFileURL.resolvingSymlinksInPath().path
        let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return file == folder || file.hasPrefix(folder + "/")
    }

    private func shared(_ function: String, _ args: [Any]) -> Reply {
        let string = { (index: Int) in args.count > index ? args[index] as? String : nil }
        switch function {
        case "__dirname":
            return .value(scriptsDirectory)
        case "__mission":
            return .value(script)
        case "fs_readFileSync":
            guard let path = string(0) else { return .value(nil) }
            let file = resolve(path, from: scriptsDirectory)
            guard inScripts(file) || file == script, let data = FileManager.default.contents(atPath: file) else {
                log("the script asked for \(file), outside the scripts folder or missing")
                return .value(nil)
            }
            // Without an encoding, a Buffer (sent as the message's data); utf8 is the only one the loader asks for.
            let encoding = string(1) ?? (args.count > 1 ? (args[1] as? [String: Any])?["encoding"] as? String : nil)
            return encoding == nil ? .bytes(data) : .value(String(decoding: data, as: UTF8.self))
        case "path_dirname":
            guard let path = string(0) else { return .value(nil) }
            return .value((path as NSString).deletingLastPathComponent)
        case "fs_realpathSync":
            guard let path = string(0), FileManager.default.fileExists(atPath: path) else { return .value(nil) }
            return .value(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        case "_statPath":
            guard let path = string(0) else { return .value(nil) }
            let full = resolve(path, from: string(1) ?? scriptsDirectory)
            var isDirectory: ObjCBool = false
            var result: [String: Any] = ["path": full, "isFile": false, "isDir": false]
            if FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory) {
                result["isFile"] = !isDirectory.boolValue
                result["isDir"] = isDirectory.boolValue
            } else {
                result["errno"] = true
            }
            return .value(result)
        default:
            // evalJs (host JavaScript), fs_writeFileSync and anything else: not here.
            log("the script asked for \(function), which isn't available")
            return .value(nil)
        }
    }

    // MARK: This Mac

    /// Whether attaching won't make macOS ask for Developer Tools Access: the user is in the _developer group (with
    /// developer mode on, DevToolsSecurity -enable), or the authorization right system.privilege.taskport, which Frida's
    /// attach needs, is approved now (asked without showing anything).
    static func debuggingApproved() -> Bool {
        if let group = getgrnam("_developer")?.pointee.gr_gid, let user = getpwuid(getuid())?.pointee {
            var groups = [Int32](repeating: 0, count: 256)
            var count = Int32(groups.count)
            if getgrouplist(user.pw_name, Int32(bitPattern: user.pw_gid), &groups, &count) >= 0,
               groups.prefix(Int(count)).contains(Int32(bitPattern: group)) {
                return true
            }
        }
        var authorization: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authorization) == errAuthorizationSuccess, let authorization else { return false }
        defer { AuthorizationFree(authorization, []) }
        let status: OSStatus = "system.privilege.taskport".withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(authorization, &rights, nil, [.extendRights], nil)
            }
        }
        return status == errAuthorizationSuccess
    }

    /// The process runs under Rosetta.
    static func isTranslated(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return info.kp_proc.p_flag & P_TRANSLATED != 0
    }

    static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// The executable's path of a process on this Mac.
    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
