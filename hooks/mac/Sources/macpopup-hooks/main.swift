// macpopup-hooks: the hooks package's Mac helper, which MacPopup starts for its text hooks (Select Hook… in the menu
// bar). It hooks games in the Parallels Windows VM with LunaTranslator's LunaHook, through MacPopupHooks.exe in
// Windows (see VM.swift and Luna.swift), and serves their lines over a WebSocket on 127.0.0.1, like the IINA plugin,
// with its own {"hooks": …} state and commands (see Server.swift and Hooks.swift).
//
//   macpopup-hooks --package <folder> --data <folder> [--vm <name or uuid>] [--manual]
//     --package   the unpacked hooks package (its Windows folder is shared with the VM)
//     --data      where the games' choices (games.json) and the VM's token are kept
//     --vm        the Parallels VM (the running one unless given)
//     --manual    no prlctl: waits for MacPopupHooks.exe opened by hand in Windows (as without Parallels Pro)
//   MACPOPUP_HOOKS_TOKEN (environment): what WebSocket clients give as their subprotocol, "macpopup-hooks.<token>"
// It prints {"port": <port>} on stdout once the WebSocket listens, logs on stderr, and ends when its stdin closes
// (MacPopup quit, or stopped it).
//
//   macpopup-hooks --package <folder> --data <folder> --export <zip>
// saves the Windows folder as a zip to open by hand in Windows (its MacPopupHooks.json names this Mac's addresses and
// the VM's token), then ends.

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
        if name == "manual" {
            arguments[name] = ""
            continue
        }
        guard let value = iterator.next() else { fatal("no value for \(argument)") }
        arguments[name] = value
    }
}
guard let package = arguments["package"], let data = arguments["data"] else {
    fatal("usage: macpopup-hooks --package <folder> --data <folder> [--vm <name or uuid>] [--manual] | --export <zip>")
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

let server = Server(token: token)
let vm = VM(folder: windowsFolder, dataDirectory: data, manual: arguments["manual"] != nil)
let hooks = Hooks(server: server, vm: vm, games: Games(directory: data))
server.start { port in
    print("{\"port\": \(port)}")
    fflush(stdout)
    vm.start(requested: arguments["vm"])
}

// MacPopup holds the other end of stdin.
Thread.detachNewThread {
    while FileHandle.standardInput.availableData.count > 0 {}
    exit(0)
}
dispatchMain()
