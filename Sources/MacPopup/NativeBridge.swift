import AppKit
import OCREngines
import WebKit

/// Functionality the bridge needs from the app.
@MainActor
protocol BridgeHost: AnyObject {
    func setHitRects(_ rects: [CGRect])
    func setOverlayDrawing(_ drawing: Bool)
    func openSettings()
    func ocrMessage(_ body: [String: Any]) -> Bool
    func overlayDisplayID() -> CGDirectDisplayID?
    func overlayMenuBarHeight() -> Double
    func setOverlayVisible(_ visible: Bool)
    func snapshotOverlay() async throws -> Data
    /// The part of the overlay's page in `rect` (in its coordinates), e.g. a popup.
    /// - Parameter fullResolution: At the display's scale, or else at 1x.
    func snapshotOverlay(rect: CGRect, fullResolution: Bool) async throws -> CGImage
    /// The window being read by the OCR overlay, or nil when there isn't one.
    /// - Parameter fullResolution: At the display's scale, or else at 1x.
    func ocrWindowScreenshot(fullResolution: Bool) async throws -> CGImage?
    func simulateMouse(x: Double, y: Double, shift: Bool)
    /// Acts as if a click, key press or controller press went to the game (see OCRController.gameInput).
    func simulateGameInput()
    /// Acts as if the sentence audio shortcut was pressed. `note` is a card added from a popup: the recording goes to
    /// that card only, replacing its sentence audio.
    func pressSentenceAudioShortcut(note: Int64?)
    /// Switches between the OCR overlay and the Floating Window (see OCRController.switchOverlay).
    func switchOverlay(from source: String)
    /// Hides the overlays or shows them again, as the menu bar's Hide Overlays.
    func toggleOverlayVisible(from source: String)
    /// A card was added or overwritten from a popup (see SentenceAudioController.cardAdded).
    func cardAdded(note: Int64, line: Int?, nested: Bool, withAudio: Bool)
    /// Notes a line that was shown, and replies with its id and what the text box does with it (see AppDelegate.noteLine).
    func noteLine(
        _ text: String, age: Double, fromOCR: Bool, transcribed: Bool, replaces: Int?, rows: [String], letters: [CGRect], breaks: Set<Int>
    ) -> [String: Any]
    /// The screenshot taken when the line with id `line` was shown, if there is one (see ScreenshotHistory).
    func bufferedScreenshot(line: Int, format: String, quality: Double, fullResolution: Bool) -> Data?
    func setOverlayCursor(_ cursor: String?)
    /// The WebSocket URLs that are connected, shown on the menu bar icon.
    func setConnectedWebsockets(_ urls: [String])
    /// What an IINA player window plays, from MacPopup's plugin.
    func iinaPlayerStatus(_ body: [String: Any])
    /// A request to the Yomitan API worked or failed, for its status on the menu bar icon.
    func reportYomitanAPIRequest(succeeded: Bool)
    func setHotkeys(_ combinations: [KeyCombination]) -> [Bool]
    var overlayIgnoresMouseEvents: Bool { get }
    /// Whether the overlay's panel shows what the page draws (see OverlayController.setDrawing).
    var overlayDrawing: Bool { get }
}

/// JS -> native calls. Web code uses `window.webkit.messageHandlers.native.postMessage({cmd, ...})`,
/// which resolves with the reply (see web/src/lib/native.js).
@MainActor
final class NativeBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "native"

    weak var host: BridgeHost?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()
    /// The `http` requests that the web side can cancel, by the id it gave them.
    private var httpRequests: [String: Task<[String: Any], Error>] = [:]

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else {
            return (nil, "Invalid message")
        }
        do {
            return (try await handle(cmd, body), nil)
        } catch {
            // (A request the page cancelled isn't a failure.)
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                let url = cmd == "http" ? (body["url"] as? String).flatMap(URL.init(string:)).map { " \($0.host ?? ""):\($0.port ?? 0)\($0.path)" } ?? "" : ""
                DebugLog.note("\(cmd)\(url) failed: \(error.localizedDescription)")
            }
            return (nil, error.localizedDescription)
        }
    }

    private func handle(_ cmd: String, _ body: [String: Any]) async throws -> Any? {
        switch cmd {
        case "getSettings":
            return SettingsStore.shared.json
        case "setSettings":
            guard let json = body["json"] as? String else { throw AppError("Missing json") }
            SettingsStore.shared.update(json: json)
            return nil
        case "http":
            guard let id = body["id"] as? String else { return try await http(body) }
            let task = Task { try await http(body) }
            httpRequests[id] = task
            defer { httpRequests[id] = nil }
            return try await task.value
        case "cancelHttp":
            // (Cancelling closes the connection: the Yomitan API then drops a request that's still waiting its turn.)
            (body["id"] as? String).flatMap { httpRequests[$0] }?.cancel()
            return nil
        case "setHitRects":
            let rects = (body["rects"] as? [[NSNumber]] ?? []).compactMap { values -> CGRect? in
                guard values.count == 4 else { return nil }
                return CGRect(x: values[0].doubleValue, y: values[1].doubleValue,
                              width: values[2].doubleValue, height: values[3].doubleValue)
            }
            host?.setHitRects(rects)
            return nil
        case "setDrawing":
            host?.setOverlayDrawing(body["drawing"] as? Bool ?? true)
            return nil
        case "screenshot":
            let format = body["format"] as? String ?? "jpeg"
            let quality = (body["quality"] as? NSNumber)?.doubleValue ?? 92
            let fullResolution = body["resolution"] as? String == "full"
            // Of a popup (for a card from a popup inside it, see snapshotPopup in overlay.js).
            if let values = body["rect"] as? [NSNumber], values.count == 4, let host {
                DebugLog.note("screenshot: of the popup the card is from")
                let rect = CGRect(x: values[0].doubleValue, y: values[1].doubleValue, width: values[2].doubleValue, height: values[3].doubleValue)
                let image = try await host.snapshotOverlay(rect: rect, fullResolution: fullResolution)
                return try ScreenCapture.encode(image, format: format, quality: quality).base64EncodedString()
            }
            // Prefers the screenshot taken when the card's line was shown (Settings → Anki Screenshot).
            let line = (body["line"] as? NSNumber)?.intValue
            if let line, let data = host?.bufferedScreenshot(line: line, format: format, quality: quality, fullResolution: fullResolution) {
                DebugLog.note("screenshot: line \(line)'s, kept since it was shown")
                return data.base64EncodedString()
            }
            DebugLog.note("screenshot: taken now (\(line.map { "none kept for line \($0)" } ?? "the card's line isn't known"))")
            // With the OCR overlay, only the window being read; otherwise the display the overlay is on.
            if let image = try await host?.ocrWindowScreenshot(fullResolution: fullResolution) {
                return try ScreenCapture.encode(image, format: format, quality: quality).base64EncodedString()
            }
            guard let displayID = host?.overlayDisplayID() else { throw AppError("No display to capture") }
            let data = try await ScreenCapture.capture(displayID: displayID, fullResolution: fullResolution, format: format, quality: quality)
            return data.base64EncodedString()
        case "mediaClip":
            guard let source = body["source"] as? [String: Any],
                  let start = (body["start"] as? NSNumber)?.doubleValue, let end = (body["end"] as? NSNumber)?.doubleValue
            else { throw AppError("Missing source or range") }
            let audio = try MediaClip.Source(source, socket: body["socket"] as? String)
            return try await MediaClip.audio(audio, start: start, end: end).base64EncodedString()
        case "mediaFrame":
            guard let source = body["source"] as? [String: Any], let time = (body["time"] as? NSNumber)?.doubleValue
            else { throw AppError("Missing source or time") }
            DebugLog.note("screenshot: the video's frame at \(String(format: "%.2f", time)) s")
            let video = try MediaClip.Source(source, socket: body["socket"] as? String)
            let png = body["format"] as? String == "png"
            let quality = (body["quality"] as? NSNumber)?.doubleValue ?? 92
            return try await MediaClip.frame(video, time: time, png: png, quality: quality).base64EncodedString()
        case "clipboard":
            // Anki's {clipboard-text} and {clipboard-image} fields (a test instance's own pasteboard in tests).
            let pasteboard = ClipboardMonitor.pasteboard
            var result: [String: Any] = [:]
            if let text = pasteboard.string(forType: .string) {
                result["text"] = text
            }
            if body["image"] as? Bool == true,
               let image = NSImage(pasteboard: pasteboard),
               let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                result["image"] = png.base64EncodedString()
            }
            return result
        case "copyText":
            let pasteboard = ClipboardMonitor.pasteboard
            pasteboard.clearContents()
            pasteboard.setString(body["text"] as? String ?? "", forType: .string)
            pasteboard.setString("", forType: ClipboardMonitor.ownType)
            return nil
        case "setHotkeys":
            let combinations = (body["hotkeys"] as? [[String: Any]] ?? []).map {
                KeyCombination(key: $0["key"] as? String ?? "", modifiers: $0["modifiers"] as? [String] ?? [])
            }
            return host?.setHotkeys(combinations) ?? []
        case "gamepadHold":
            GamepadController.shared.setHold(body["hold"] as? Bool ?? false)
            return nil
        case "line":
            return host?.noteLine(
                body["text"] as? String ?? "", age: (body["age"] as? NSNumber)?.doubleValue ?? 0, fromOCR: body["ocr"] as? Bool ?? false,
                transcribed: body["transcribed"] as? Bool ?? false, replaces: (body["replaces"] as? NSNumber)?.intValue, rows: body["rows"] as? [String] ?? [],
                letters: (body["letters"] as? [[Double]] ?? []).filter { $0.count == 4 }.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) },
                breaks: Self.paragraphBreaks(body)
            ) ?? [:]
        case "lines":
            // The text box's lines as shown, or (without them) those it starts with (see SavedLines).
            guard let shown = body["lines"] as? [[String: Any]] else {
                return SavedLines.shared.linesToRestore.map { ["text": $0.text, "time": $0.time.timeIntervalSince1970 * 1000] }
            }
            SavedLines.shared.shown(shown.compactMap { line in
                (line["text"] as? String).map {
                    SavedLines.Line(text: $0, time: Date(timeIntervalSince1970: ((line["time"] as? NSNumber)?.doubleValue ?? 0) / 1000))
                }
            })
            return nil
        case "gamePause":
            // A popup opened or closed (see updateGamePause in overlay.js); replies once the game is frozen.
            await GamePause.shared.setPaused(body["pause"] as? Bool ?? false)
            return nil
        case "pressSentenceAudio":
            // From Anki Audio's controller buttons (see overlay.js).
            guard SentenceAudioController.isEnabled(SettingsStore.shared.dictionary) else { return nil }
            host?.pressSentenceAudioShortcut(note: nil)
            return nil
        case "switchOverlay":
            // From the overlay switch's controller buttons (see overlay.js).
            host?.switchOverlay(from: body["from"] as? String ?? "page")
            return nil
        case "toggleOverlayVisible":
            // From the overlay hide buttons (see overlay.js).
            host?.toggleOverlayVisible(from: body["from"] as? String ?? "page")
            return nil
        case "cardAdded":
            guard let note = (body["note"] as? NSNumber)?.int64Value else { throw AppError("Missing note") }
            host?.cardAdded(
                note: note, line: (body["line"] as? NSNumber)?.intValue, nested: body["nested"] as? Bool ?? false,
                withAudio: body["withAudio"] as? Bool ?? false
            )
            return nil
        case "openMedia":
            // A dictionary image clicked in a popup, which Yomitan opens in a new tab: in its default app, from a
            // temporary copy named after it.
            guard let content = body["content"] as? String, let data = Data(base64Encoded: content) else {
                throw AppError("Invalid media")
            }
            let name = ((body["path"] as? String ?? "") as NSString).lastPathComponent
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("macpopup-media-\(UUID().uuidString)-\(name.isEmpty ? "image" : name)")
            try data.write(to: file)
            NSWorkspace.shared.open(file)
            return nil
        case "frontmostApp":
            // Stands in for Yomitan's page title ({document-title}): the app being read, e.g. the game.
            return NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        case "menuBarHeight":
            return host?.overlayMenuBarHeight() ?? 0
        case "ocr":
            // Whether it's done (for readNow, whether the window is read).
            return host?.ocrMessage(body) ?? false
        case "openSettings":
            host?.openSettings()
            return nil
        case "setOverlayVisible":
            host?.setOverlayVisible(body["visible"] as? Bool ?? true)
            return nil
        case "debugSnapshot":
            // Development hook, only available together with MACPOPUP_TEST_SCRIPT.
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil,
                  let path = body["path"] as? String, let host else { throw AppError("Unavailable") }
            try await host.snapshotOverlay().write(to: URL(fileURLWithPath: path))
            return nil
        case "debugMouse":
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil, let host else {
                throw AppError("Unavailable")
            }
            host.simulateMouse(
                x: (body["x"] as? NSNumber)?.doubleValue ?? 0,
                y: (body["y"] as? NSNumber)?.doubleValue ?? 0,
                shift: body["shift"] as? Bool ?? false
            )
            return ["ignoresMouseEvents": host.overlayIgnoresMouseEvents]
        case "debugOverlayDrawing":
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil, let host else {
                throw AppError("Unavailable")
            }
            return host.overlayDrawing
        case "debugGameInput":
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil, let host else {
                throw AppError("Unavailable")
            }
            host.simulateGameInput()
            return nil
        case "debugSentenceAudio":
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil, let host else {
                throw AppError("Unavailable")
            }
            host.pressSentenceAudioShortcut(note: (body["note"] as? NSNumber)?.int64Value)
            return nil
        case "debugHooks":
            // Development hook, only available together with MACPOPUP_TEST_SCRIPT: the text hooks' helper started as
            // Select Hook… does (kept running as if its panel were open), a command sent to it, or it stopped; the
            // reply is what TextHooks knows.
            guard DevelopmentEnvironment["MACPOPUP_TEST_SCRIPT"] != nil else { throw AppError("Unavailable") }
            let hooks = TextHooks.shared
            switch body["action"] as? String {
            case "start":
                hooks.isPanelOpen = true
                hooks.start(.vm(nil))
            case "mac":
                // For an app on this Mac (MacPopup itself unless a pid is given), as with a Mac app's window captured.
                hooks.isPanelOpen = true
                hooks.start(.mac((body["pid"] as? NSNumber)?.int32Value ?? getpid()))
            case "send":
                hooks.send(body["command"] as? [String: Any] ?? [:])
            case "stop":
                hooks.isPanelOpen = false
                hooks.stop()
            case "restart":
                // As the panel's Try Again.
                hooks.restart()
            case "close":
                // As the panel closed: the helper stops unless a game is hooked (or being hooked).
                hooks.isPanelOpen = false
            case "updateScripts":
                await hooks.updateScripts()
            case "export":
                // Beside the data folder (the run folder).
                try await hooks.exportWindowsHelper(to: TextHooks.dataDirectory.deletingLastPathComponent().appendingPathComponent("export.zip"))
            default:
                break
            }
            let state = hooks.state
            var reply: [String: Any] = ["running": hooks.isRunning]
            reply["problem"] = hooks.problem ?? NSNull()
            reply["setup"] = state?.setup.state ?? NSNull()
            reply["message"] = state?.setup.message ?? NSNull()
            // The menu bar's status line, as shown.
            reply["status"] = AppDelegate.shownHooksStatus ?? NSNull()
            reply["manual"] = state?.setup.manual ?? NSNull()
            reply["quit"] = state?.setup.quit ?? NSNull()
            reply["outdated"] = state?.setup.outdated ?? NSNull()
            reply["game"] = state?.game?.state ?? NSNull()
            reply["programs"] = state?.programs.map(\.name) ?? []
            reply["mac"] = state?.mac.map { ["name": $0.name, "script": $0.script ?? NSNull()] as [String: Any] } ?? NSNull()
            reply["scripts"] = state?.scripts?.map(\.file) ?? []
            reply["approval"] = state?.game?.approval ?? NSNull()
            reply["network"] = state?.game?.network ?? NSNull()
            reply["mode"] = state?.game?.mode ?? NSNull()
            let options: [[String: Any]] = state?.game?.options?.items?.map { ["id": $0.id, "value": $0.value.json] } ?? []
            reply["options"] = options
            reply["agentScripts"] = hooks.scripts?.commit ?? NSNull()
            reply["scriptsMessage"] = hooks.scriptsMessage ?? NSNull()
            reply["scriptsLoader"] = FileManager.default.fileExists(atPath: TextHooks.scriptsDirectory.appendingPathComponent("libLoader.js").path)
            let threads: [[String: Any]] = state?.threads.map { ["key": $0.key, "order": $0.order ?? -1] } ?? []
            reply["threads"] = threads
            reply["hookCodes"] = state?.hookCodes ?? []
            return reply
        case "websockets":
            host?.setConnectedWebsockets(body["connected"] as? [String] ?? [])
            return nil
        case "iinaPlayer":
            host?.iinaPlayerStatus(body)
            return nil
        case "yomitanApiRequest":
            host?.reportYomitanAPIRequest(succeeded: body["succeeded"] as? Bool ?? false)
            return nil
        case "setCursor":
            host?.setOverlayCursor(body["cursor"] as? String)
            return nil
        case "log":
            FileHandle.standardError.write("[web] \(body["message"] ?? "")\n".data(using: .utf8)!)
            return nil
        case "debugLog":
            // (Not once the setting is off: the log was deleted then.)
            if let json = body["json"] as? String, DebugLog.isOn { DebugLog.append(json) }
            return nil
        default:
            throw AppError("Unknown command \(cmd)")
        }
    }

    private func http(_ body: [String: Any]) async throws -> [String: Any] {
        guard let string = body["url"] as? String, let url = URL(string: string) else {
            throw AppError("Invalid URL")
        }
        var request = URLRequest(url: url, timeoutInterval: (body["timeout"] as? NSNumber)?.doubleValue ?? 30)
        request.httpMethod = body["method"] as? String ?? "POST"
        if let requestBody = body["body"] as? String {
            request.httpBody = requestBody.data(using: .utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let httpResponse = response as? HTTPURLResponse
        let status = httpResponse?.statusCode ?? 0
        // Binary responses (e.g. audio) come back as base64, with their content type.
        if body["binary"] as? Bool == true {
            return [
                "status": status,
                "body": data.base64EncodedString(),
                "contentType": httpResponse?.value(forHTTPHeaderField: "Content-Type") ?? "",
            ]
        }
        return ["status": status, "body": String(decoding: data, as: UTF8.self)]
    }

    /// Where a settled reading's paragraphs start, in characters of its normalized text (see ShownLines.note), from its
    /// rows' texts (`rows`) and the indices of the rows that start one (`breaks`, see paragraphBreaks in ocr-layer.js).
    private static func paragraphBreaks(_ body: [String: Any]) -> Set<Int> {
        let starts = Set((body["breaks"] as? [NSNumber] ?? []).map(\.intValue))
        var breaks = Set<Int>(), count = 0
        for (index, row) in (body["rows"] as? [String] ?? []).enumerated() {
            if starts.contains(index) { breaks.insert(count) }
            count += ShownLines<Void>.normalized(row).count
        }
        return breaks
    }
}

