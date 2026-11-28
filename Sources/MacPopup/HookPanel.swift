import AppKit
import PauseHelperInterface
import SwiftUI

/// What Select Hook… hooks, from the captured window: a Windows program in Parallels' VM window (picked from its
/// programs), in Coherence mode the window's own program, whose exe Parallels' app for it names, or else the Mac app
/// itself (with an Agent script).
struct HookTarget {
    enum Kind {
        case vmWindow, coherence, macApp
    }

    var kind: Kind
    var title: String
    /// The window's app on this Mac.
    var pid: pid_t
    /// The VM, by name or uuid (the running one when nil).
    var vm: String?
    /// For Coherence, the program's exe in Windows.
    var exePath: String?

    /// The captured window's, if there's one.
    @MainActor static func current() -> HookTarget? {
        guard let window = OCRController.savedWindow() else { return nil }
        let app = NSRunningApplication(processIdentifier: window.ownerPID)
        let bundleID = app?.bundleIdentifier ?? ""
        if PauseHelper.isParallelsWinApp(bundleID: bundleID) {
            let info = app?.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary }
            // com.parallels.winapp.<program>.<VM's uuid>
            return HookTarget(kind: .coherence, title: window.title, pid: window.ownerPID, vm: bundleID.split(separator: ".").last.map(String.init),
                              exePath: info?["CFBundleGetInfoString"] as? String)
        }
        if bundleID == "com.parallels.desktop.console" {
            // The VM window's title is the VM's name.
            return HookTarget(kind: .vmWindow, title: window.title, pid: window.ownerPID, vm: window.title.isEmpty ? nil : window.title)
        }
        return HookTarget(kind: .macApp, title: window.title, pid: window.ownerPID)
    }
}

/// The Select Hook… panel: the game, then its text threads, live.
@MainActor
final class HookPanelController: NSObject, NSWindowDelegate {
    private var window: NSPanel?
    /// Opens Settings at a section.
    var openSettings: (String) -> Void = { _ in }

    func show(above level: NSWindow.Level) {
        let target = HookTarget.current()
        let hooks = TextHooks.shared
        if let target, hooks.manifest != nil { hooks.start(target.kind == .macApp ? .mac(target.pid) : .vm(target.vm)) }
        hooks.isPanelOpen = true
        if window == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                backing: .buffered, defer: false
            )
            panel.title = "Select Hook"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.delegate = self
            panel.contentMinSize = NSSize(width: 460, height: 360)
            window = panel
            panel.center()
        }
        window?.contentViewController = NSHostingController(rootView: HookView(hooks: hooks, target: target, openSettings: openSettings))
        window?.level = NSWindow.Level(rawValue: level.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        TextHooks.shared.isPanelOpen = false
    }
}

private struct HookView: View {
    @ObservedObject var hooks: TextHooks
    let target: HookTarget?
    let openSettings: (String) -> Void
    @State private var selection: Int?
    @State private var showAll = false
    @State private var hookCode = ""
    @State private var scriptSearch = ""
    @State private var script: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = unsupported ?? hooks.problem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    if unsupported == nil {
                        Button("Try Again") { hooks.restart() }
                    }
                }
                Spacer()
            } else if let state = hooks.state {
                if state.setup.state != "connected" {
                    setup(state.setup)
                }
                if state.setup.outdated == true {
                    HStack {
                        Label("MacPopupHooks in Windows is from another hooks package: save the Windows helper again, and replace the extracted folder with the new one.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Settings") { openSettings("Text Hooks") }
                    }
                }
                if let game = state.game, game.state != "ended" {
                    hooked(game, state)
                } else {
                    if let game = state.game {
                        Text("\(game.name) is no longer hooked\(game.message.map { ": \($0)" } ?? "").").foregroundStyle(.secondary)
                    }
                    if let app = state.mac {
                        scripts(state, app)
                    } else {
                        programs(state)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Starting…")
                }
                Spacer()
            }
        }
        .padding(16)
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity, alignment: .topLeading)
    }

    private var unsupported: String? {
        guard hooks.manifest != nil else { return "Import the hooks package in Settings → Text Hooks first." }
        switch target?.kind {
        case nil: return "Select the captured window first: the game’s, a Mac app’s, Parallels’ window, or a Windows program’s in Coherence."
        default: return nil
        }
    }

    @ViewBuilder private func setup(_ setup: TextHooks.State.Setup) -> some View {
        switch setup.state {
        case "failed":
            HStack {
                Label(setup.message ?? "Couldn’t reach Windows", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Spacer()
                Button("Try Again") { hooks.restart() }
            }
        case "waiting" where setup.manual == true:
            // Parallels Standard (no prlctl): the user opens the helper in Windows.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(setup.quit == true ? "MacPopupHooks was quit in Windows: open it there again." : "Waiting for MacPopupHooks in Windows.")
                }
                Text("Open MacPopupHooks.exe in Windows, from the folder extracted from the zip that Save Windows Helper… in Settings → Text Hooks saves.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open Settings") { openSettings("Text Hooks") }
            }
        case "waiting" where setup.quit == true:
            HStack {
                Label("MacPopupHooks was quit in Windows", systemImage: "pause.circle").foregroundStyle(.secondary)
                Spacer()
                Button("Start Again") { hooks.restart() }
            }
        default:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(setup.message ?? "Starting…")
            }
        }
    }

    // MARK: Choosing the program

    /// Programs with a window, except Windows' own (all of them with Show All), the ones hooked before first.
    private func shown(_ programs: [TextHooks.State.Program]) -> [TextHooks.State.Program] {
        let own = ["macpopuphooks.exe", "macpopuphooks32.exe"]
        let listed = programs.filter { program in
            !own.contains(program.name.lowercased())
                && (showAll || (!program.titles.isEmpty && !program.path.lowercased().hasPrefix(#"c:\windows\"#)))
        }
        return listed.sorted { a, b in
            (a.remembered ? 0 : 1, a.name.lowercased()) < (b.remembered ? 0 : 1, b.name.lowercased())
        }
    }

    /// The captured window's program: in Coherence, by its exe; otherwise by its window's title.
    private func preselected(_ programs: [TextHooks.State.Program]) -> Int? {
        if let path = target?.exePath?.lowercased(), let program = programs.first(where: { $0.path.lowercased() == path }) {
            return program.pid
        }
        if let title = target?.title, !title.isEmpty, let program = programs.first(where: { $0.titles.contains(title) }) {
            return program.pid
        }
        return programs.first(where: \.remembered)?.pid
    }

    @ViewBuilder private func programs(_ state: TextHooks.State) -> some View {
        let programs = shown(state.programs)
        Text("Game").font(.headline)
        List(programs, selection: $selection) { program in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(program.name)
                    if program.remembered {
                        Text("Hooked before").font(.caption).foregroundStyle(.secondary)
                    }
                    if program.arch == "arm64" {
                        Text("ARM64: can’t be hooked").font(.caption).foregroundStyle(.orange)
                    }
                }
                if let title = program.titles.first {
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .tag(program.pid)
        }
        .listStyle(.bordered)
        .onAppear { if selection == nil { selection = preselected(programs) } }
        .onChange(of: state.programs.map(\.pid)) { if selection == nil { selection = preselected(shown(state.programs)) } }
        HStack {
            Toggle("Show all programs", isOn: $showAll)
            Spacer()
            Button("Refresh") { hooks.send(["cmd": "programs"]) }
            Button("Hook") {
                guard let selection else { return }
                hooks.send(["cmd": "hook", "pid": selection])
            }
            .keyboardShortcut(.defaultAction)
            .disabled(state.setup.state != "connected" || !programs.contains { $0.pid == selection && $0.arch != "arm64" })
        }
    }

    // MARK: Choosing the script (an app on this Mac)

    /// The scripts matching the search (by name or file), the one chosen before first.
    private func shown(_ scripts: [TextHooks.State.Script], chosen: String?) -> [TextHooks.State.Script] {
        let words = scriptSearch.split(separator: " ")
        let matching = scripts.filter { script in
            words.allSatisfy { script.name.localizedCaseInsensitiveContains($0) || script.file.localizedCaseInsensitiveContains($0) }
        }
        guard let chosen, let first = matching.firstIndex(where: { $0.file == chosen }) else { return matching }
        return [matching[first]] + matching.prefix(first) + matching.suffix(from: first + 1)
    }

    @ViewBuilder private func scripts(_ state: TextHooks.State, _ app: TextHooks.State.MacApp) -> some View {
        let all = state.scripts ?? []
        let scripts = shown(all, chosen: app.script)
        Text("\(app.name): Agent script").font(.headline)
        TextField("Search the scripts (\(all.count))", text: $scriptSearch).textFieldStyle(.roundedBorder)
        List(scripts, selection: $script) { item in
            HStack(spacing: 6) {
                Text(item.name)
                if item.file == app.script {
                    Text("Chosen before").font(.caption).foregroundStyle(.secondary)
                }
            }
            .tag(item.file)
        }
        .listStyle(.bordered)
        .onAppear { if script == nil { script = app.script } }
        HStack {
            if all.isEmpty {
                Text("No Agent scripts: download them in Settings → Text Hooks → Agent scripts.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Settings…") { openSettings("Text Hooks") }
            Button("Hook") {
                guard let script else { return }
                hooks.send(["cmd": "hook", "mode": "agent", "script": script])
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!all.contains { $0.file == script })
        }
    }

    // MARK: The hooked game

    @ViewBuilder private func hooked(_ game: TextHooks.State.Game, _ state: TextHooks.State) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(game.name).font(.headline)
                status(game, state).font(.callout).foregroundStyle(game.state == "failed" ? .orange : .secondary)
            }
            Spacer()
            Button(game.state == "failed" ? "Choose Another" : "Unhook") {
                if game.state == "failed" { hooks.send(["cmd": game.mode == "agent" ? "scripts" : "programs"]) }
                hooks.unhook()
            }
        }
        if game.mode == "agent" {
            if let file = game.script {
                Text("Script: \(state.scripts?.first { $0.file == file }?.name ?? file)").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        } else if game.state == "connected" {
            threads(state)
            HStack {
                TextField("Hook code (H-code), for games LunaHook doesn’t find text in", text: $hookCode)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(insertHookCode)
                Button("Insert", action: insertHookCode).disabled(hookCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } else {
            Spacer()
        }
    }

    private func status(_ game: TextHooks.State.Game, _ state: TextHooks.State) -> Text {
        switch game.state {
        case "attaching" where game.approval == true:
            Text("Confirm Developer Tools Access in macOS: it asks for an administrator’s name and password, once every 10 hours.")
        case "attaching": Text("Attaching to the app…")
        case "failed" where game.mode == "agent": Text(game.message ?? "Couldn’t hook the app.")
        case _ where game.mode == "agent":
            Text(game.text == true ? "Hooked: the script’s lines go to MacPopup." : "Hooked: play until the game shows text.")
        case "injecting": Text("Loading LunaHook into the game…")
        case "elevating": Text("The game runs as administrator: confirm the prompt in Windows.")
        case "failed": Text(game.message ?? "Couldn’t hook the game.")
        default:
            if state.threads.isEmpty {
                Text("Hooked\(game.engine.map { " (\($0))" } ?? ""): advance the game to show its text threads.")
            } else {
                Text("Hooked\(game.engine.map { " (\($0))" } ?? ""): tick the threads with the game’s text, in the order to show them.")
            }
        }
    }

    private func threads(_ state: TextHooks.State) -> some View {
        let selected = state.threads.filter { $0.order != nil }.sorted { $0.order! < $1.order! }.map(\.key)
        return List(state.threads) { thread in
            HStack(alignment: .top, spacing: 8) {
                Toggle(isOn: Binding(get: { thread.order != nil }, set: { on in
                    var keys = selected.filter { $0 != thread.key }
                    if on { keys.append(thread.key) }
                    hooks.send(["cmd": "select", "threads": keys])
                })) { EmptyView() }
                .toggleStyle(.checkbox)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if let order = thread.order, selected.count > 1 {
                            Text("\(order + 1)").font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 5).background(Capsule().fill(.tint))
                        }
                        Text(thread.name).font(.callout.bold())
                        Text(thread.hc).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Text(thread.last).font(.callout).lineLimit(2).textSelection(.enabled)
                }
            }
            .padding(.vertical, 2)
        }
        .listStyle(.bordered)
    }

    private func insertHookCode() {
        let code = hookCode.trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty else { return }
        hooks.send(["cmd": "hookCode", "code": code])
        hookCode = ""
    }
}
