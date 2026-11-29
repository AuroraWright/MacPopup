// The Windows side: MacPopupHooks.exe (hooks/windows), the hooks package's helper in Windows, which connects to this
// helper (port 47110) and says hello with the VM's token (<data>/vm-token, made once), its protocol and its package's
// version. The package's Windows folder
// holds it, LunaTranslator's DLLs and MacPopupHooks.json, where it finds the Mac and the token when opened by hand.
//
// With Parallels' prlctl (Pro and Business editions) and a running VM: the VM and its address come from prlctl, the
// listener is on the Mac's address on the VM's network only, the Windows folder is shared with the VM as MacPopupHooks
// (read-only), and the helper is started when none connects within 2.5 s: through prlctl exec, as the user logged
// into Windows, copied to %LOCALAPPDATA%\MacPopupHooks first. A helper of another protocol or package version is
// asked to quit and started again (any, with --replace: for working on it).
//
// Without (Parallels Standard), or with --manual: it listens on all addresses, for connections from private networks
// only, and waits for a helper the user opened in Windows, from the folder or from a zip of it (export). One of another
// protocol is refused (and asked to quit, as it would connect again every 2 s).

import Foundation
import Network

let prlctlPath = "/usr/local/bin/prlctl"

final class VM {
    /// Whether Windows' helper is connected, as the state's "setup".
    enum Setup: Equatable {
        case starting
        /// For the helper to connect: in automatic mode it's starting, in manual mode the user has to open it.
        case waiting(String)
        /// Waiting too, for a helper quit in Windows: it won't connect again until it's started again.
        case quit
        case connected
        case failed(String)
    }

    let port: UInt16 = 47110
    let token: String
    /// How this helper and MacPopupHooks.exe work together (windowsProtocol in hooks/windows/MacPopupHooks.cpp): raised
    /// when they no longer can with one of another package.
    static let windowsProtocol = 1
    /// The hooks package's version (its manifest's), which MacPopupHooks.exe has too.
    let version: String
    let folder: String
    let share = #"\\Mac\MacPopupHooks"#
    /// The Parallels VM, when the helper is started through prlctl.
    private(set) var vm: String?
    private var macAddress: String?
    /// No prlctl: the user opens the helper in Windows.
    let manual: Bool
    /// With prlctl: the helper running in Windows is replaced whatever its version.
    let alwaysReplace: Bool

    private let queue = DispatchQueue(label: "macpopup-hooks.vm")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var hello: [String: Any]?
    private let helloSignal = DispatchSemaphore(value: 0)
    /// The setup is done: later hellos are reconnections.
    private var started = false
    /// prlctl exec, which stays while the helper runs (it waits for what it started); ended once the helper is up.
    private var launcher: Process?

    /// On the main queue: the setup changed, an event came, the helper connected again (after a break).
    var onSetup: (Setup) -> Void = { _ in }
    var onEvent: ([String: Any]) -> Void = { _ in }
    var onReconnect: () -> Void = {}

    init(folder: String, dataDirectory: String, manual: Bool = false, alwaysReplace: Bool = false) {
        self.folder = folder
        self.manual = manual
        self.alwaysReplace = alwaysReplace
        let manifest = FileManager.default.contents(atPath: (folder as NSString).deletingLastPathComponent + "/manifest.json")
        version = (manifest.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["version"] as? String ?? ""
        let tokenPath = dataDirectory + "/vm-token"
        if let saved = try? String(contentsOfFile: tokenPath, encoding: .utf8), saved.count >= 32 {
            token = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            token = randomToken()
            try? FileManager.default.createDirectory(atPath: dataDirectory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: tokenPath, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        }
    }

    /// Finds the VM (`requested`, by name or uuid, or else the running one), shares the folder and starts the helper,
    /// off the main queue.
    func start(requested: String?) {
        Thread.detachNewThread { self.setUp(requested: requested) }
    }

    private func report(_ setup: Setup) {
        switch setup {
        case .waiting(let message): log("waiting: \(message)")
        case .failed(let message): log("failed: \(message)")
        default: break
        }
        DispatchQueue.main.async { self.onSetup(setup) }
    }

    private func setUp(requested: String?) {
        log("setting up for \(requested.map { "VM \($0)" } ?? "the running VM")")
        report(.starting)
        if !manual, FileManager.default.isExecutableFile(atPath: prlctlPath),
           let list = (try? JSONSerialization.jsonObject(with: VM.prlctl(["list", "--json"]))) as? [[String: Any]] {
            let running = list.filter { $0["status"] as? String == "running" }
            // (A uuid with or without its dashes and braces: Coherence's apps have it without.)
            let uuid = { (text: String?) in text?.lowercased().filter { $0.isHexDigit } }
            let entry = running.first { $0["name"] as? String == requested || (uuid($0["uuid"] as? String) == uuid(requested) && requested != nil) }
                ?? running.first
            guard let name = entry?["name"] as? String else {
                report(.failed("No Parallels virtual machine is running"))
                return
            }
            let info = (try? JSONSerialization.jsonObject(with: VM.prlctl(["list", "-i", name, "--json"]))) as? [[String: Any]]
            let addresses = (info?.first?["Network"] as? [String: Any])?["ipAddresses"] as? [[String: Any]] ?? []
            guard let address = addresses.first(where: { $0["type"] as? String == "ipv4" })?["ip"] as? String else {
                report(.failed("No network address yet for \(name) (make sure Parallels Tools is running)"))
                return
            }
            guard let mac = VM.localAddress(near: address) else {
                report(.failed("This Mac has no IP address on \(name)’s network"))
                return
            }
            vm = name
            macAddress = mac
            log("\(name) at \(address), this Mac at \(mac)")
            if let problem = shareFolder() {
                report(.failed(problem))
                return
            }
        }
        writeConfig()
        if let problem = listen() {
            report(.failed(problem))
            return
        }
        guard let vm else {
            log("no prlctl: waiting on port \(port) for MacPopupHooks.exe, opened in Windows")
            report(.waiting("Open MacPopupHooks.exe in Windows"))
            helloSignal.wait()
            log("connected, MacPopupHooks \(hello?["version"] as? String ?? "?")")
            queue.sync { started = true }
            report(.connected)
            return
        }
        if helloSignal.wait(timeout: .now() + 2.5) == .timedOut {
            report(.waiting("Starting MacPopupHooks in \(vm)"))
            launch()
            guard helloSignal.wait(timeout: .now() + 30) == .success else {
                report(.failed("MacPopupHooks didn’t start in \(vm)"))
                return
            }
        }
        // (Not one started just now.)
        if let hello, VM.mismatch(hello) != nil || hello["version"] as? String != version || (alwaysReplace && launcher == nil) {
            log("MacPopupHooks \(hello["version"] as? String ?? "?") (protocol \(hello["protocol"] as? Int ?? 0)) running in Windows, "
                + "\(version) in the package: replacing it")
            report(.waiting("Updating MacPopupHooks in \(vm)"))
            send(["cmd": "quit"])
            Thread.sleep(forTimeInterval: 1)
            launch()
            guard helloSignal.wait(timeout: .now() + 30) == .success else {
                report(.failed("MacPopupHooks didn’t start in \(vm)"))
                return
            }
            if let hello = self.hello, let problem = VM.mismatch(hello) {
                report(.failed(problem))
                return
            }
        }
        launcher?.terminate()
        log("connected, MacPopupHooks \(hello?["version"] as? String ?? "?")")
        queue.sync { started = true }
        report(.connected)
    }

    static func prlctl(_ arguments: [String]) -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: prlctlPath)
        process.arguments = arguments
        // Not the helper's stdin: prlctl exec makes its stdin non-blocking (the helper ends when its stdin closes).
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return Data() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }

    /// This Mac's IPv4 addresses (with their netmasks), Parallels' networks (bridge, vnic) first, then the others.
    static func localAddresses() -> [(name: String, address: in_addr_t, mask: in_addr_t)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [(name: String, address: in_addr_t, mask: in_addr_t)] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = entry?.pointee, let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  let rawMask = entry.ifa_netmask, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let own = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = rawMask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            // Link-local 169.254/16.
            guard UInt32(bigEndian: own) >> 16 != 0xA9FE else { continue }
            result.append((String(cString: entry.ifa_name), own, mask))
        }
        let parallels = { (name: String) in name.hasPrefix("bridge") || name.hasPrefix("vnic") }
        return result.filter { parallels($0.name) } + result.filter { !parallels($0.name) }
    }

    static func text(_ address: in_addr_t) -> String {
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var copy = in_addr(s_addr: address)
        inet_ntop(AF_INET, &copy, &text, socklen_t(text.count))
        return String(cString: text)
    }

    /// This Mac's IPv4 address on the network of address.
    static func localAddress(near address: String) -> String? {
        var target = in_addr()
        guard inet_pton(AF_INET, address, &target) == 1 else { return nil }
        return localAddresses().first { $0.address & $0.mask == target.s_addr & $0.mask }.map { text($0.address) }
    }

    /// MacPopupHooks.json in the folder: where the helper finds the Mac (each address in turn) and its token.
    private func writeConfig() {
        writeConfig(in: folder, addresses: macAddress.map { [$0] } ?? VM.localAddresses().map { VM.text($0.address) })
    }

    @discardableResult private func writeConfig(in folder: String, addresses: [String]) -> Bool {
        let config: [String: Any] = ["mac": addresses, "port": Int(port), "token": token]
        guard let json = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) else { return false }
        return FileManager.default.createFile(atPath: folder + "/MacPopupHooks.json", contents: json, attributes: [.posixPermissions: 0o600])
    }

    /// The folder as a zip of a MacPopupHooks folder, with MacPopupHooks.json naming every address of this Mac
    /// (Parallels' networks first): for opening the helper by hand in Windows. A problem, if any.
    func export(to zip: String) -> String? {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("macpopup-hooks-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("MacPopupHooks").path
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            try manager.copyItem(atPath: folder, toPath: copy)
        } catch {
            return "couldn’t copy the Windows folder: \(error.localizedDescription)"
        }
        guard writeConfig(in: copy, addresses: VM.localAddresses().map { VM.text($0.address) }) else {
            return "couldn’t create MacPopupHooks.json"
        }
        // Made beside the copy, then moved into place whole.
        let made = staging.appendingPathComponent("MacPopupHooks.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        // (No macOS metadata: ._ files in Windows.)
        process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", "--keepParent", copy, made.path]
        do { try process.run() } catch { return "couldn’t run ditto: \(error.localizedDescription)" }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "couldn’t create the zip" }
        try? manager.removeItem(atPath: zip)
        do {
            try manager.moveItem(at: made, to: URL(fileURLWithPath: zip))
        } catch {
            return "couldn’t save the zip: \(error.localizedDescription)"
        }
        return nil
    }

    /// An address of a private network (10/8, 172.16/12, 192.168/16, 169.254/16; IPv6 link-local and unique local),
    /// where a VM is.
    static func isPrivate(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        var ipv4: IPv4Address?
        switch host {
        case .ipv4(let address):
            ipv4 = address
        case .ipv6(let address):
            if let mapped = address.asIPv4 {
                ipv4 = mapped
            } else {
                let bytes = [UInt8](address.rawValue)
                return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
            }
        default:
            return false
        }
        guard let ipv4 else { return false }
        let bytes = [UInt8](ipv4.rawValue)
        return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] & 0xF0 == 16) || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 169 && bytes[1] == 254)
    }

    /// The VM's MacPopupHooks shared folder (read-only), added if missing or pointed at the folder if elsewhere. A
    /// problem, if any.
    private func shareFolder() -> String? {
        guard let vm else { return nil }
        let info = String(decoding: VM.prlctl(["list", "-i", vm]), as: UTF8.self)
        let line = info.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("MacPopupHooks (") }
        let wanted = "path='\(folder)'"
        if let line, line.contains(wanted), line.contains("mode='ro'") { return nil }
        log("sharing \(folder) with \(vm) as MacPopupHooks (read-only)")
        if info.contains("Host Shared Folders: (-)") {
            _ = VM.prlctl(["set", vm, "--shf-host", "on"])
        }
        let description = "MacPopup text hooks (read-only)"
        if line != nil {
            _ = VM.prlctl(["set", vm, "--shf-host-set", "MacPopupHooks", "--path", folder, "--mode", "ro", "--shf-description", description])
        } else {
            _ = VM.prlctl(["set", vm, "--shf-host-add", "MacPopupHooks", "--path", folder, "--mode", "ro", "--shf-description", description])
        }
        guard String(decoding: VM.prlctl(["list", "-i", vm]), as: UTF8.self).contains(wanted) else {
            return "Couldn’t share the Windows hooks folder with \(vm)"
        }
        return nil
    }

    /// Listens for the helper; a problem, if any.
    private func listen() -> String? {
        let parameters = NWParameters.tcp
        if let macAddress {
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(macAddress), port: NWEndpoint.Port(rawValue: port)!)
        }
        do {
            listener = macAddress == nil ? try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!) : try NWListener(using: parameters)
        } catch {
            return "Couldn’t listen on port \(port) for Windows: \(error.localizedDescription)"
        }
        listener?.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        // Waited for (up to 5 s), so a port in use is what's reported, not the helper not starting.
        let settled = DispatchSemaphore(value: 0)
        var waited = false
        var problem: String?
        listener?.stateUpdateHandler = { [weak self, port] state in
            switch state {
            case .ready where !waited:
                waited = true
                settled.signal()
            case .failed(let error):
                let message = "Couldn’t listen on port \(port) for Windows: \(error.localizedDescription)"
                if waited {
                    self?.report(.failed(message))
                } else {
                    waited = true
                    problem = message
                    settled.signal()
                }
            default:
                break
            }
        }
        listener?.start(queue: queue)
        _ = settled.wait(timeout: .now() + 5)
        return queue.sync {
            waited = true
            return problem
        }
    }

    /// Starts the helper in Windows; a prlctl exec that fails at once (Parallels refuses one now and then, "PrlJob_
    /// GetResult: Invalid argument") is tried again 2 s later, twice, while no helper has connected.
    private func launch(retries: Int = 2) {
        guard let vm, let macAddress else { return }
        log("starting MacPopupHooks in \(vm)")
        let local = #"%LOCALAPPDATA%\MacPopupHooks"#
        let command = #"xcopy /D /Y /Q /I /C "\#(share)" "\#(local)" >nul & start "" "\#(local)\MacPopupHooks.exe" --mac \#(macAddress):\#(port) --token \#(token)"#
        // Not waited for: the helper connects when it's up.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: prlctlPath)
        process.arguments = ["exec", vm, "--current-user", "cmd", "/c", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        let token = token
        process.terminationHandler = { process in
            // (Stopped once the helper connected, or ended on its own: why, if it failed.)
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .replacingOccurrences(of: token, with: "…").trimmingCharacters(in: .whitespacesAndNewlines)
            log("prlctl exec ended (\(process.terminationReason == .uncaughtSignal ? "signal" : "status") \(process.terminationStatus))"
                + (message.isEmpty ? "" : ": \(message)"))
            guard process.terminationReason == .exit, process.terminationStatus != 0, retries > 0 else { return }
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.connection == nil else { return }
                self.launch(retries: retries - 1)
            }
        }
        do {
            try process.run()
        } catch {
            log("couldn’t run prlctl exec: \(error.localizedDescription)")
            return
        }
        launcher = process
    }

    private func accept(_ connection: NWConnection) {
        // Listening on every address (no VM): only from private networks.
        guard macAddress != nil || VM.isPrivate(connection.endpoint) else {
            log("refused a connection from \(connection.endpoint), outside private networks")
            connection.cancel()
            return
        }
        var pending = Data()
        var greeted = false
        var quitInWindows = false
        func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data { pending.append(data) }
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[pending.startIndex..<end]
                    pending.removeSubrange(pending.startIndex...end)
                    guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                    if !greeted {
                        guard object["hello"] as? String == "MacPopupHooks", object["token"] as? String == self.token else {
                            log("a connection from Windows without the token, from \(connection.endpoint)")
                            connection.cancel()
                            return
                        }
                        // (Before the setup's done with prlctl, the setup replaces it.)
                        if self.vm == nil || self.started, let problem = VM.mismatch(object) {
                            log("refused MacPopupHooks \(object["version"] as? String ?? "?") (protocol \(object["protocol"] as? Int ?? 0)) "
                                + "from \(connection.endpoint)")
                            let quit = (try? JSONSerialization.data(withJSONObject: ["cmd": "quit"])) ?? Data()
                            connection.send(content: quit + Data([10]), completion: .contentProcessed { _ in connection.cancel() })
                            self.report(.failed(problem))
                            return
                        }
                        greeted = true
                        let again = self.started
                        self.connection?.cancel()
                        self.connection = connection
                        self.hello = object
                        self.helloSignal.signal()
                        if again {
                            log("connected again")
                            self.report(.connected)
                            DispatchQueue.main.async { self.onReconnect() }
                        }
                    } else if object["event"] as? String == "quitInWindows" {
                        quitInWindows = true
                        log("quit in Windows")
                    } else {
                        DispatchQueue.main.async { self.onEvent(object) }
                    }
                }
                if complete || error != nil {
                    connection.cancel()
                    if self.connection === connection {
                        self.connection = nil
                        log(quitInWindows ? "MacPopupHooks was quit in Windows" : "disconnected from Windows; it connects again by itself")
                        self.report(quitInWindows ? .quit : .waiting("Waiting for MacPopupHooks in Windows"))
                    }
                    return
                }
                receive()
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func send(_ object: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: object) else { return }
        queue.async {
            self.connection?.send(content: json + Data([10]), completion: .contentProcessed { _ in })
        }
    }

    /// Why the helper in Windows that said `hello` can't be used with this one, if it can't: another protocol.
    private static func mismatch(_ hello: [String: Any]) -> String? {
        let other = hello["protocol"] as? Int ?? 0
        if other < windowsProtocol {
            return "MacPopupHooks in Windows is too old for this hooks package. Save the Windows helper again in Settings → Text Hooks, extract and run it again in Windows."
        }
        if other > windowsProtocol {
            return "MacPopupHooks in Windows is from a newer hooks package. Save the Windows helper again in Settings → Text Hooks, extract and run it again in Windows."
        }
        return nil
    }
}

/// 24 random bytes in hex.
func randomToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { fatal("no random bytes") }
    return bytes.map { String(format: "%02x", $0) }.joined()
}
