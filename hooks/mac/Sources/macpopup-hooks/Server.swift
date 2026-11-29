// The WebSocket MacPopup connects to: on 127.0.0.1 only, at a port of the system's choosing, for clients giving the
// token as their subprotocol ("macpopup-hooks.<token>") and, from a browser, only from MacPopup's own page (Origin
// macpopup://app). Web pages in any browser can open WebSockets to localhost, so without the token they're refused.
//
// To clients:
//   {"sentence": <text>, "source": "luna"}   to all (MacPopup's overlay page uses them): a line of the hooked game's
//                                            selected threads
//   {"hooks": <state>}                       to those that sent {"hooks": {"cmd": "subscribe"}} (MacPopup itself):
//                                            what the helper is doing, whole each time it changes (see Hooks.state)
// From clients, {"hooks": <command>} (see Hooks.command); anything else is ignored.

import Foundation
import Network

final class Server {
    static let origin = "macpopup://app"

    private let queue = DispatchQueue(label: "macpopup-hooks.websocket")
    private let token: String
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// The clients sent the state.
    private var subscribers: Set<ObjectIdentifier> = []
    /// A command from a client, on the main queue.
    var onCommand: ([String: Any]) -> Void = { _ in }

    init(token: String) {
        self.token = token
    }

    /// Listens, then calls ready with the port (on the main queue).
    func start(ready: @escaping (UInt16) -> Void) {
        let parameters = NWParameters(tls: nil)
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        let subprotocol = "macpopup-hooks.\(token)"
        options.setClientRequestHandler(queue) { subprotocols, headers in
            let origin = headers.first { $0.name.caseInsensitiveCompare("Origin") == .orderedSame }?.value
            guard subprotocols.contains(subprotocol), origin == nil || origin == Self.origin else {
                log("refused a WebSocket client (\(origin.map { "from \($0)" } ?? "without the token"))")
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: subprotocol)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        do {
            listener = try NWListener(using: parameters)
        } catch {
            fatal("WebSocket: \(error)")
        }
        listener?.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener?.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                fatal("WebSocket: \(error)")
            case .ready:
                guard let port = self?.listener?.port?.rawValue else { return }
                DispatchQueue.main.async { ready(port) }
            default:
                break
            }
        }
        listener?.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.connections[id] = nil
                self?.subscribers.remove(id)
            default:
                break
            }
        }
        connections[id] = connection
        connection.start(queue: queue)
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            if error != nil {
                connection.cancel()
                return
            }
            if let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let command = object["hooks"] as? [String: Any] {
                if command["cmd"] as? String == "subscribe" { self?.subscribers.insert(ObjectIdentifier(connection)) }
                DispatchQueue.main.async { self?.onCommand(command) }
            }
            self?.receive(connection)
        }
    }

    func send(_ object: [String: Any], subscribersOnly: Bool = false) {
        guard let json = try? JSONSerialization.data(withJSONObject: object) else { return }
        queue.async {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
            for (id, connection) in self.connections where !subscribersOnly || self.subscribers.contains(id) {
                connection.send(content: json, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
    }
}
