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
        // Closing only hides the panel: its views are let go so a field being edited saves its value (on leaving it, or
        // going away), as Return would.
        window?.makeFirstResponder(nil)
        window?.contentViewController = nil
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
    /// The Windows program whose Agent script is being chosen.
    @State private var agentProgram: TextHooks.State.Program?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = unsupported ?? hooks.problem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").labelStyle(.tight)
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
                if let game = state.game, game.state != "ended" {
                    hooked(game, state)
                } else {
                    if let game = state.game {
                        Text("\(game.name) is no longer hooked\(game.message.map { ": \($0)" } ?? "").").foregroundStyle(.secondary)
                    }
                    if let app = state.mac {
                        scripts(state, for: app.name, chosen: app.script) { hooks.send(["cmd": "hook", "mode": "agent", "script": $0]) }
                    } else if let program = agentProgram {
                        scripts(state, for: program.name, chosen: program.script, back: { agentProgram = nil }) {
                            hooks.send(["cmd": "hook", "pid": program.pid, "mode": "agent", "script": $0])
                            agentProgram = nil
                        }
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
        guard let manifest = hooks.manifest else { return "Import the hooks package in Settings → Text Hooks first." }
        if let problem = manifest.problem { return problem }
        switch target?.kind {
        case nil: return "Select a captured window first (a game, Mac app, Parallels VM, or Coherence window)."
        default: return nil
        }
    }

    @ViewBuilder private func setup(_ setup: TextHooks.State.Setup) -> some View {
        switch setup.state {
        case "failed":
            HStack {
                Label(setup.message ?? "Couldn’t reach Windows", systemImage: "exclamationmark.triangle.fill").labelStyle(.tight).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                // (Opened by hand: a helper refused in Windows is replaced from Settings.)
                if setup.manual == true { Button("Settings…") { openSettings("Text Hooks") } }
                Button("Try Again") { hooks.restart() }
            }
        case "waiting" where setup.manual == true:
            // Parallels Standard (no prlctl): the user opens the helper in Windows.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(setup.quit == true ? "MacPopupHooks was closed in Windows. Reopen it to continue." : "Waiting for MacPopupHooks in Windows.")
                }
                Text("Extract the zip saved via Settings → Text Hooks → Save Windows Helper… and open MacPopupHooks.exe in Windows.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Settings…") { openSettings("Text Hooks") }
            }
        case "waiting" where setup.quit == true:
            HStack {
                Label("MacPopupHooks was closed in Windows", systemImage: "pause.circle").labelStyle(.tight).foregroundStyle(.secondary)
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
                        Text(program.mode == "agent" ? "Previously hooked (Agent)" : "Previously hooked (LunaHook)").font(.caption).foregroundStyle(.secondary)
                    }
                    if program.arch == "arm64" {
                        Text("ARM64 (unsupported)").font(.caption).foregroundStyle(.orange)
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
            Toggle("Show all", isOn: $showAll)
            Spacer()
            Button("Refresh") {
                forgetEnded(state)
                hooks.send(["cmd": "programs"])
            }
            let program = programs.first { $0.pid == selection }
            let ready = state.setup.state == "connected" && program != nil
            // The way it was hooked before is the default.
            Button("Agent Script…") {
                forgetEnded(state)
                script = nil
                scriptSearch = ""
                agentProgram = program
            }
            .disabled(!ready)
            .keyboardShortcut(program?.mode == "agent" ? .defaultAction : nil)
            Button("Hook with LunaHook") {
                guard let selection else { return }
                hooks.send(["cmd": "hook", "pid": selection])
            }
            .keyboardShortcut(program?.mode == "agent" ? nil : .defaultAction)
            .disabled(!ready || program?.arch == "arm64")
        }
    }

    /// "<game> is no longer hooked" goes once the user moves on (the helper forgets the game).
    private func forgetEnded(_ state: TextHooks.State) {
        if state.game?.state == "ended" { hooks.unhook() }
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

    @ViewBuilder private func scripts(_ state: TextHooks.State, for name: String, chosen: String?, back: (() -> Void)? = nil,
                                      hook: @escaping (String) -> Void) -> some View {
        let all = state.scripts ?? []
        let scripts = shown(all, chosen: chosen)
        Text("Agent: \(name)").font(.headline)
        TextField("Search scripts (\(all.count))", text: $scriptSearch).textFieldStyle(.roundedBorder)
        List(scripts, selection: $script) { item in
            HStack(spacing: 6) {
                Text(item.name)
                if item.file == chosen {
                    Text("Previously selected").font(.caption).foregroundStyle(.secondary)
                }
            }
            .tag(item.file)
        }
        .listStyle(.bordered)
        .onAppear { if script == nil { script = chosen } }
        HStack {
            if let back {
                Button("Back", action: back)
            }
            if all.isEmpty {
                Text("No Agent scripts found. Download them in Settings → Text Hooks → Agent scripts.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Settings…") { openSettings("Text Hooks") }
            Button("Hook") {
                guard let script else { return }
                hook(script)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!all.contains { $0.file == script })
        }
    }

    // MARK: The hooked game

    @ViewBuilder private func hooked(_ game: TextHooks.State.Game, _ state: TextHooks.State) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(game.mode == "agent" ? "Agent" : "LunaHook"): \(game.name)").font(.headline)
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
            if let alert = game.alert {
                Label(Self.plainText(alert.message), systemImage: alert.type == "error" || alert.type == "danger" ? "exclamationmark.triangle.fill" : "info.circle").labelStyle(.tight)
                    .font(.callout)
                    .foregroundStyle(alert.type == "error" || alert.type == "danger" ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if game.state == "connected", let options = game.options {
                AgentOptionsView(options: options) { id, value in
                    hooks.send(["cmd": "option", "id": id, "value": value])
                }
            } else {
                Spacer()
            }
        } else if game.state == "connected" {
            threads(state)
            HStack {
                TextField("Hook code (H-code) if text isn’t detected automatically", text: $hookCode)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(insertHookCode)
                Button("Insert", action: insertHookCode).disabled(hookCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            // The codes inserted, kept for the game (inserted again each time it's hooked).
            ForEach(state.hookCodes, id: \.self) { code in
                HStack {
                    Text(code).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).copyable(code)
                    Spacer()
                    Button("Remove") { hooks.send(["cmd": "removeHookCode", "code": code]) }
                        .controlSize(.small)
                        .help("Removes the hook from the game and from the saved hook list")
                }
            }
        } else {
            Spacer()
        }
    }

    private func status(_ game: TextHooks.State.Game, _ state: TextHooks.State) -> Text {
        switch game.state {
        case "attaching" where game.approval == true:
            Text("Approve Developer Tools Access in macOS when prompted (requires an administrator password every 10 hours).")
        case "attaching" where game.network == true:
            Text("Allow MacPopup to access local networks when prompted so it can reach Windows (System Settings → Privacy & Security → Local Network).")
        case "attaching": Text("Attaching to the game…")
        case "connected" where game.resuming == true: Text("Waiting for Windows (VM paused or asleep). Hooking will resume automatically.")
        case "failed" where game.mode == "agent": Text(game.message ?? "Couldn’t hook the app.")
        case _ where game.mode == "agent":
            Text(game.text == true ? "Hooked: receiving text from the script." : "Hooked: advance the game until text appears.")
        case "injecting": Text("Loading LunaHook into the game…")
        case "elevating": Text("This game runs as administrator; approve the prompt in Windows.")
        case "failed": Text(game.message ?? "Couldn’t hook the game.")
        default:
            if state.threads.isEmpty {
                Text("Hooked\(game.engine.map { " (\($0))" } ?? ""): advance the game to detect text threads.")
            } else {
                Text("Hooked\(game.engine.map { " (\($0))" } ?? ""): select the threads containing game text, in display order.")
            }
        }
    }

    /// An Agent script's HTML (its options' help, its alerts) as plain text.
    static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
                    Text(thread.last).font(.callout).lineLimit(2).copyable(thread.last)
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

/// An Agent script's options (libUI.js), as its page in Agent shows them: checkboxes, numbers, texts, choices (several
/// for a multiple one) and buttons, each with its help.
private struct AgentOptionsView: View {
    let options: TextHooks.State.Options
    let set: (String, Any) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(options.title.isEmpty ? "Options" : options.title).font(.headline)
            let description = HookView.plainText(options.description)
            if !description.isEmpty {
                Text(description).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // In a box like the threads' list, with the bottom faded while more options are below: overlay scroll bars
            // don't show there are more.
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(options.items ?? []) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            control(item).disabled(item.readOnly)
                            let help = HookView.plainText(item.help)
                            if !help.isEmpty {
                                Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 4
            } action: { _, below in
                moreBelow = below
            }
            .overlay(alignment: .bottom) {
                if moreBelow {
                    ZStack(alignment: .bottom) {
                        LinearGradient(colors: [Color(nsColor: .textBackgroundColor).opacity(0), Color(nsColor: .textBackgroundColor)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 36)
                        Image(systemName: "chevron.compact.down").font(.title3).foregroundStyle(.secondary).padding(.bottom, 3)
                    }
                    .allowsHitTesting(false)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }

    @State private var moreBelow = false

    @ViewBuilder private func control(_ item: TextHooks.State.Options.Item) -> some View {
        switch (item.type, item.value) {
        case ("checkbox", _):
            Toggle(item.label, isOn: Binding(get: { item.value == .bool(true) }, set: { set(item.id, $0) }))
                .toggleStyle(.checkbox)
        case ("button", _):
            Button(item.label) { set(item.id, NSNull()) }
        case ("select", .strings(let selected)) where item.multiple:
            Text(item.label)
            ForEach(item.choices ?? [], id: \.value) { choice in
                Toggle(choice.label, isOn: Binding(get: { selected.contains(choice.value) }, set: { on in
                    let values = (item.choices ?? []).map(\.value).filter { $0 == choice.value ? on : selected.contains($0) }
                    set(item.id, values)
                }))
                .toggleStyle(.checkbox)
            }
        case ("select", _):
            Picker(item.label, selection: Binding(get: { item.value.string ?? "" }, set: { set(item.id, $0) })) {
                ForEach(item.choices ?? [], id: \.value) { Text($0.label).tag($0.value) }
            }
            .fixedSize()
        case ("number", _):
            LabeledContent(item.label) {
                CommitNumberField(value: item.value.number ?? 0) { set(item.id, $0) }
            }
        default:
            LabeledContent(item.label) {
                CommitTextField(value: item.value.string ?? "", placeholder: "", monospaced: false, bordered: true) { set(item.id, $0) }
            }
        }
    }
}

/// A number field that sends its value when edited (Return, leaving it, or the panel closed).
private struct CommitNumberField: View {
    let value: Double
    let commit: (Double) -> Void
    @State private var text = ""
    /// What was sent last, until the value changes: sent once.
    @State private var sent: String?
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(width: 90)
            .focused($focused)
            .onAppear { text = Self.format(value) }
            .onChange(of: value) {
                sent = nil
                if !focused { text = Self.format(value) }
            }
            .onSubmit(save)
            .onChange(of: focused) { if !focused { save() } }
            .onDisappear(perform: save)
    }

    private func save() {
        guard text != Self.format(value), text != sent else { return }
        if let number = Double(text.trimmingCharacters(in: .whitespaces)) {
            sent = text
            commit(number)
        } else {
            text = Self.format(value)
        }
    }

    private static func format(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }
}

private extension View {
    /// Copy in the text's context menu, for a text cut to a few lines: a selectable one is drawn whole once selected,
    /// over what's around it.
    func copyable(_ text: String) -> some View {
        contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}
