// Agent mode: an Agent script (0xDC00/scripts) running in a game on this Mac through frida-core, as Agent runs it:
// its loader, libLoader.js(.qjs) from the scripts folder, in Frida's QuickJS runtime, which asks this side for what
// Agent's bundle.js answers (initSharedFunction: the script's path, the scripts folder, reading files) and sends the
// game's text as {cmd: "copy"}. Host code (Agent's evalJs) is never run. Script options (libUI.js) aren't shown yet:
// their requests get Agent's empty answers.
//
// Attaching to a game needs macOS's Developer Tools Access (an administrator's approval, which lasts 10 hours and is
// shared): while macOS asks, the attach waits. Apps under Rosetta can't be attached to (Frida 16.7.19: "Process is
// dead"), nor protected ones (hardened runtime, System Integrity Protection): both are said as such.

import AppKit
import CFrida
import Foundation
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

    let pid: pid_t
    /// The game's key in games.json: its executable's path.
    let path: String
    let name: String
    /// The script's full path.
    let script: String
    let scriptsDirectory: String
    private(set) var state = State.attaching
    private(set) var problem: String?
    /// macOS is asking for Developer Tools Access (it wasn't approved when the attach started).
    private(set) var waitingForApproval = false
    /// A line came.
    private(set) var hadText = false

    private let changed: () -> Void
    private let emit: (String) -> Void
    /// Frida's sync calls, which can block (the attach, while macOS asks).
    private let queue = DispatchQueue(label: "macpopup-hooks.agent")
    private var session: OpaquePointer?
    private var fridaScript: OpaquePointer?
    private var unhooked = false

    /// On the main queue: changed when the state did, emit with each line.
    init(pid: pid_t, path: String, name: String, script: String, scriptsDirectory: String,
         changed: @escaping () -> Void, emit: @escaping (String) -> Void) {
        self.pid = pid
        self.path = path
        self.name = name
        self.script = script
        self.scriptsDirectory = scriptsDirectory
        self.changed = changed
        self.emit = emit
    }

    func start() {
        if Self.isTranslated(pid) {
            fail("\(name) runs under Rosetta (as an Intel app, or with Open using Rosetta): it can’t be hooked. Open it without Rosetta if it runs natively.")
            return
        }
        // macOS asks for an administrator's approval first, unless given in the last 10 hours.
        waitingForApproval = !Self.debuggingApproved()
        queue.async { [self] in
            guard let device = Self.localDevice() else {
                DispatchQueue.main.async { self.fail("Frida couldn’t start on this Mac") }
                return
            }
            // While macOS asks, Frida's attach times out now and then: tried again for 5 minutes.
            let started = Date()
            var session: OpaquePointer?
            var failure: (code: Int32, message: String)?
            repeat {
                var error: UnsafeMutablePointer<GError>?
                session = frida_device_attach_sync(device, guint(pid), nil, nil, &error)
                failure = error.map { (Int32($0.pointee.code), String(cString: $0.pointee.message)) }
                if let error { g_error_free(error) }
            } while session == nil && failure?.code == Int32(FRIDA_ERROR_TIMED_OUT.rawValue) && Date().timeIntervalSince(started) < 300
                && !unhooked
            guard let session else {
                let (code, message) = failure ?? (0, "")
                log("attaching to \(name) (pid \(pid)) failed: \(message) (code \(code))")
                DispatchQueue.main.async { self.fail(self.attachProblem(code: code, message: message)) }
                return
            }
            self.session = session
            // The signals' context: this Agent, kept until the session is detached (always its last signal).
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
                log("Agent script \((self.script as NSString).lastPathComponent) loaded in \(self.name) (pid \(self.pid))")
                self.state = .connected
                self.waitingForApproval = false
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
            return "The scripts folder has no libLoader.js (Agent’s loader)"
        }
        if let error {
            defer { g_error_free(error) }
            return "Agent’s loader didn’t start: \(String(cString: error.pointee.message))"
        }
        fridaScript = created
        g_signal_connect_data(UnsafeMutableRawPointer(created), "message", unsafeBitCast(Self.message, to: GCallback.self),
                              context, nil, GConnectFlags(rawValue: 0))
        frida_script_load_sync(created, nil, &error)
        if let error {
            defer { g_error_free(error) }
            return "The script didn’t load: \(String(cString: error.pointee.message))"
        }
        return nil
    }

    func unhook() {
        unhooked = true
        queue.async { [self] in
            guard let session else { return }
            frida_session_detach_sync(session, nil, nil)
        }
    }

    private func fail(_ message: String) {
        guard state != .ended else { return }
        state = .failed
        problem = message
        waitingForApproval = false
        changed()
    }

    private func attachProblem(code: Int32, message: String) -> String {
        if !Self.isRunning(pid) { return "\(name) is no longer running" }
        if Self.isTranslated(pid) {
            return "\(name) runs under Rosetta (as an Intel app, or with Open using Rosetta): it can’t be hooked. Open it without Rosetta if it runs natively."
        }
        switch code {
        case Int32(FRIDA_ERROR_PERMISSION_DENIED.rawValue), Int32(FRIDA_ERROR_NOT_SUPPORTED.rawValue):
            return "macOS prevented MacPopup from hooking \(name): the app is protected (signed with the hardened runtime, or part of macOS)."
        case Int32(FRIDA_ERROR_TIMED_OUT.rawValue):
            return "Hooking \(name) timed out: Developer Tools Access wasn’t confirmed in macOS."
        default:
            return "Couldn’t hook \(name): \(message)"
        }
    }

    // MARK: Frida's signals (on Frida's thread)

    private static let detached: @convention(c) (OpaquePointer?, FridaSessionDetachReason, OpaquePointer?, gpointer?) -> Void = { _, reason, _, context in
        guard let context else { return }
        let agent = Unmanaged<Agent>.fromOpaque(context).takeRetainedValue()
        DispatchQueue.main.async {
            log("Agent detached from \(agent.name) (reason \(reason.rawValue))")
            guard agent.state != .failed else { return }
            agent.state = .ended
            agent.waitingForApproval = false
            if reason != FRIDA_SESSION_DETACH_REASON_APPLICATION_REQUESTED, reason != FRIDA_SESSION_DETACH_REASON_PROCESS_TERMINATED {
                agent.problem = "Frida lost \(agent.name) (reason \(reason.rawValue))"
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
        case "rpc_send", "loadHtml", "localStorage_global", "localStorage_setItem", "localStorage_removeItem", "localStorage_clear":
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

    private static var device: OpaquePointer?

    /// Frida's local device, made once.
    private static func localDevice() -> OpaquePointer? {
        if let device { return device }
        let manager = frida_device_manager_new()
        var error: UnsafeMutablePointer<GError>?
        device = frida_device_manager_get_device_by_type_sync(manager, FRIDA_DEVICE_TYPE_LOCAL, 0, nil, &error)
        if let error {
            log("Frida's local device: \(String(cString: error.pointee.message))")
            g_error_free(error)
        }
        return device
    }

    /// Whether macOS's Developer Tools Access (the authorization right system.privilege.taskport, which Frida's
    /// attach needs) is approved now, asked without showing anything.
    static func debuggingApproved() -> Bool {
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
