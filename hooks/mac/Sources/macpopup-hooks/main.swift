// macpopup-hooks: the hooks package's Mac helper, which MacPopup starts for its text hooks (Select Hook… in the menu
// bar). It hooks games in the Parallels Windows VM with LunaTranslator's LunaHook, through MacPopupHooks.exe in
// Windows (see VM.swift and Luna.swift), or apps on this Mac with Agent's scripts (Agent.swift), and serves their lines over a WebSocket on 127.0.0.1, like the IINA plugin,
// with its own {"hooks": …} state and commands (see Server.swift and Hooks.swift).
//
//   macpopup-hooks --package <folder> --data <folder> [--vm <name or uuid>] [--manual]
//     --package   the unpacked hooks package (its Windows folder is shared with the VM)
//     --data      where the games' choices (games.json) and the VM's token are kept
//     --vm        the Parallels VM (the running one unless given)
//     --manual    no prlctl: waits for MacPopupHooks.exe opened by hand in Windows (as without Parallels Pro)
//     --mac       an app on this Mac, by pid, to hook with an Agent script: no VM
//     --scripts   Agent's scripts folder (<data>/AgentScripts, where MacPopup downloads them, unless given)
//   MACPOPUP_HOOKS_TOKEN (environment): what WebSocket clients give as their subprotocol, "macpopup-hooks.<token>"
// It prints {"port": <port>} on stdout once the WebSocket listens, logs on stderr, and ends when its stdin closes
// (MacPopup quit, or stopped it).
//
//   macpopup-hooks --package <folder> --data <folder> --export <zip>
// saves the Windows folder as a zip to open by hand in Windows (its MacPopupHooks.json names this Mac's addresses and
// the VM's token), then ends.

import AppKit
import CFrida
import Foundation

func fatal(_ message: String) -> Never {
    FileHandle.standardError.write("macpopup-hooks: \(message)\n".data(using: .utf8)!)
    exit(1)
}

func log(_ message: String) {
    FileHandle.standardError.write("[hooks] \(message)\n".data(using: .utf8)!)
}

var arguments: [String: String] = [:]
do {
    var iterator = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = iterator.next() {
        guard argument.hasPrefix("--") else { fatal("unexpected argument \(argument)") }
        let name = String(argument.dropFirst(2))
        if name == "manual" || name == "replace" {
            arguments[name] = ""
            continue
        }
        guard let value = iterator.next() else { fatal("no value for \(argument)") }
        arguments[name] = value
    }
}
guard let package = arguments["package"], let data = arguments["data"] else {
    fatal("usage: macpopup-hooks --package <folder> --data <folder> [--vm <name or uuid> [--replace] | --manual | --mac <pid>] [--scripts <folder>] | --export <zip>")
}
let windowsFolder = URL(fileURLWithPath: package).standardizedFileURL.appendingPathComponent("Windows").path
if let zip = arguments["export"] {
    let vm = VM(folder: windowsFolder, dataDirectory: data)
    if let problem = vm.export(to: zip) { fatal(problem) }
    print("{\"exported\": true}")
    exit(0)
}
guard let token = ProcessInfo.processInfo.environment["MACPOPUP_HOOKS_TOKEN"], token.count >= 32 else {
    fatal("no MACPOPUP_HOOKS_TOKEN")
}
let scripts = URL(fileURLWithPath: arguments["scripts"] ?? data + "/AgentScripts").standardizedFileURL.path

var mac: (pid: pid_t, name: String, path: String)?
if let value = arguments["mac"] {
    guard let pid = pid_t(value), let path = Agent.executablePath(pid) else { fatal("no process \(value) on this Mac") }
    let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? (path as NSString).lastPathComponent
    mac = (pid, name, path)
}
// Frida unpacks its helper into the temporary folder: the data folder's, not wherever TMPDIR (unset by MacPopup)
// would lead.
let temporary = URL(fileURLWithPath: data).standardizedFileURL.appendingPathComponent("Frida").path
try? FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
setenv("TMPDIR", temporary, 1)
frida_init()

let server = Server(token: token)
let vm = mac == nil
    ? VM(folder: windowsFolder, dataDirectory: data, manual: arguments["manual"] != nil, alwaysReplace: arguments["replace"] != nil) : nil
let hooks = Hooks(server: server, vm: vm, mac: mac, scriptsDirectory: scripts, games: Games(directory: data))
server.start { port in
    print("{\"port\": \(port)}")
    fflush(stdout)
    vm?.start(requested: arguments["vm"])
}

// MacPopup holds the other end of stdin.
Thread.detachNewThread {
    while FileHandle.standardInput.availableData.count > 0 {}
    DispatchQueue.main.sync { hooks.endSession() }
    exit(0)
}
dispatchMain()
