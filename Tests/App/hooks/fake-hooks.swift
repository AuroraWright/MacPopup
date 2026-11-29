// fake-hooks: stands in for the hooks package's helper (hooks/mac's macpopup-hooks) in app tests, without Parallels:
// started by MacPopup as that is (--package, --data, MACPOPUP_HOOKS_TOKEN), it prints its port, serves the same
// WebSocket (the token as subprotocol) and plays a game being hooked with LunaHook:
//   connected: Windows' helper is connected, Game.exe (hooked before) and notepad.exe (ARM64) are running
//   {"cmd": "hook", "pid": 7240}   Game.exe is hooked: two threads, the second selected (as remembered), whose line
//                                  is then sent: 「テストの台詞です。」 With "slow": true, 1 s later.
//   {"cmd": "select", "threads"}   the selection; the first thread's next line is sent if it's selected
//   {"cmd": "unhook"}              the game ended
//   {"cmd": "hook", "pid": 7240, "mode": "agent", "script"}   Game.exe hooked with an Agent script instead, with two
//                                  options (a checkbox, on, and a choice), and the script's line is sent:
//                                  「エージェントで読んだ台詞。」
//   {"cmd": "option", "id", "value"}   the option set
// With --mac <pid>, an app on this Mac hooked with an Agent script instead:
//   connected: the app (Test Game), two scripts, Game_B.js chosen before
//   {"cmd": "hook", "mode": "agent", "script"}   attaching, then (0.3 s later) macOS asks for Developer Tools Access,
//                                                hooked after 1 s, and the script's line is sent: 「エージェントの台詞です。」
// Every command but subscribe (sent by MacPopup on connecting; the state goes to every client here) is written to
// hooks-commands.jsonl beside the data folder (the run folder, in tests), and its arguments to hooks-arguments.json, for
// the test to check.
import Foundation
import Network

var arguments: [String: String] = [:]
var iterator = CommandLine.arguments.dropFirst().makeIterator()
while let name = iterator.next(), let value = iterator.next() { arguments[String(name.dropFirst(2))] = value }
let data = arguments["data"]!
let runFolder = (data as NSString).deletingLastPathComponent
FileManager.default.createFile(atPath: runFolder + "/hooks-arguments.json",
                               contents: try! JSONSerialization.data(withJSONObject: Array(CommandLine.arguments.dropFirst())))
let macPid = arguments["mac"].flatMap { Int($0) }
let token = ProcessInfo.processInfo.environment["MACPOPUP_HOOKS_TOKEN"]!
let queue = DispatchQueue(label: "fake-hooks")
var connections: [NWConnection] = []

let threads: [(key: String, name: String, hc: String, last: String)] = [
    ("HS0@0 ctx=0 ctx2=0", "GetGlyphOutlineA", "HS0@0", "メニュー"),
    ("HQ-8@5C970D:Game.exe ctx=1 ctx2=0", "MAGES_text", "HQ-8@5C970D:Game.exe", "テストの台詞です。"),
]
var selected = ["HQ-8@5C970D:Game.exe ctx=1 ctx2=0"]
var game: [String: Any]?
var optionValues: [String: Any] = ["debateText": true, "speaker": "name"]

func state() -> [String: Any] {
    if let macPid {
        return [
            "protocol": 1,
            "setup": ["state": "connected", "vm": NSNull(), "mac": true],
            "mac": ["pid": macPid, "name": "Test Game", "path": "/Applications/Test Game.app/Contents/MacOS/Test Game", "script": "Game_B.js"],
            "scripts": [["file": "Game_A.js", "name": "Game A"], ["file": "Game_B.js", "name": "Game B"]],
            "programs": [],
            "game": game ?? NSNull(),
            "threads": [],
            "hookCodes": [],
        ]
    }
    return [
        "protocol": 1,
        "setup": ["state": "connected", "vm": "Windows 11"],
        "programs": [
            ["pid": 7240, "name": "Game.exe", "path": #"C:\Games\Game.exe"#, "arch": "x86", "titles": ["STEINS;GATE"], "remembered": true],
            ["pid": 4100, "name": "notepad.exe", "path": #"C:\Program Files\WindowsApps\Notepad\notepad.exe"#, "arch": "arm64", "titles": ["Untitled - Notepad"], "remembered": false],
        ],
        "scripts": [["file": "Game_A.js", "name": "Game A"]],
        "game": game ?? NSNull(),
        "threads": game == nil || game?["mode"] as? String == "agent" ? [] : threads.map { thread in
            ["key": thread.key, "name": thread.name, "hc": thread.hc, "last": thread.last, "order": selected.firstIndex(of: thread.key).map { $0 as Any } ?? NSNull()]
        },
        "hookCodes": [],
    ]
}

func send(_ object: [String: Any]) {
    let json = try! JSONSerialization.data(withJSONObject: object)
    let context = NWConnection.ContentContext(identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    for connection in connections {
        connection.send(content: json, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }
}

func command(_ command: [String: Any]) {
    guard command["cmd"] as? String != "subscribe" else { return }
    let log = try! JSONSerialization.data(withJSONObject: command, options: [.sortedKeys]) + Data([10])
    let file = runFolder + "/hooks-commands.jsonl"
    if let handle = FileHandle(forWritingAtPath: file) {
        handle.seekToEndOfFile()
        handle.write(log)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: file, contents: log)
    }
    switch command["cmd"] as? String {
    case "hook" where macPid != nil:
        game = ["pid": macPid!, "name": "Test Game", "path": "/Applications/Test Game.app/Contents/MacOS/Test Game", "mode": "agent",
                "state": "attaching", "approval": false, "script": command["script"] ?? ""]
        send(["hooks": state()])
        queue.asyncAfter(deadline: .now() + 0.3) {
            game?["approval"] = true
            send(["hooks": state()])
        }
        queue.asyncAfter(deadline: .now() + 1.3) {
            game?["state"] = "connected"
            game?["approval"] = false
            send(["hooks": state()])
            queue.asyncAfter(deadline: .now() + 0.5) { send(["sentence": "「エージェントの台詞です。」", "source": "agent"]) }
        }
    case "hook" where command["mode"] as? String == "agent":
        game = ["pid": 7240, "name": "Game.exe", "path": #"C:\Games\Game.exe"#, "mode": "agent", "state": "connected",
                "script": command["script"] ?? "", "text": false, "options": optionsState()]
        send(["hooks": state()])
        queue.asyncAfter(deadline: .now() + 0.5) { send(["sentence": "「エージェントで読んだ台詞。」", "source": "agent"]) }
    case "option":
        if let id = command["id"] as? String { optionValues[id] = command["value"] ?? NSNull() }
        game?["options"] = optionsState()
        send(["hooks": state()])
    case "hook":
        queue.asyncAfter(deadline: .now() + (command["slow"] as? Bool == true ? 1 : 0)) {
            game = ["pid": 7240, "name": "Game.exe", "path": #"C:\Games\Game.exe"#, "mode": "luna", "state": "connected", "engine": "_5pb"]
            send(["hooks": state()])
            queue.asyncAfter(deadline: .now() + 0.5) { send(["sentence": "「テストの台詞です。」", "source": "luna"]) }
        }
    case "select":
        selected = command["threads"] as? [String] ?? []
        send(["hooks": state()])
        if selected.contains(threads[0].key) {
            queue.asyncAfter(deadline: .now() + 0.5) { send(["sentence": "メニューを開いた。", "source": "luna"]) }
        }
    case "unhook":
        game?["state"] = "ended"
        send(["hooks": state()])
    default:
        break
    }
}

func optionsState() -> [String: Any] {
    [
        "title": "Game", "description": "Configure <b>which</b> hooks are enabled.",
        "items": [
            ["id": "debateText", "type": "checkbox", "label": "Debate Text", "help": "Repeated text.<br>Maybe off.",
             "value": optionValues["debateText"]!, "multiple": false, "readOnly": false],
            ["id": "speaker", "type": "select", "label": "Speaker", "help": "", "value": optionValues["speaker"]!,
             "choices": [["value": "name", "label": "Name"], ["value": "none", "label": "None"]], "multiple": false, "readOnly": false],
        ],
    ]
}

let parameters = NWParameters(tls: nil)
let options = NWProtocolWebSocket.Options()
options.setClientRequestHandler(queue) { subprotocols, _ in
    subprotocols.contains("macpopup-hooks.\(token)")
        ? NWProtocolWebSocket.Response(status: .accept, subprotocol: "macpopup-hooks.\(token)")
        : NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
}
parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
let listener = try! NWListener(using: parameters)
listener.newConnectionHandler = { connection in
    connections.append(connection)
    connection.stateUpdateHandler = { if case .ready = $0 { send(["hooks": state()]) } }
    connection.start(queue: queue)
    func receive() {
        connection.receiveMessage { message, _, _, error in
            guard error == nil else { return }
            if let message, let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
               let hooks = object["hooks"] as? [String: Any] { command(hooks) }
            receive()
        }
    }
    receive()
}
listener.stateUpdateHandler = { state in
    if case .ready = state, let port = listener.port?.rawValue {
        print("{\"port\": \(port)}")
        fflush(stdout)
    }
}
listener.start(queue: queue)
Thread.detachNewThread {
    while FileHandle.standardInput.availableData.count > 0 {}
    exit(0)
}
dispatchMain()
