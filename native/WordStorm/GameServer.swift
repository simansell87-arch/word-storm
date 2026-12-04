import Foundation
import Network

/// Runs the whole game on this device so phones only need to be on the same Wi-Fi.
///
/// - An HTTP listener serves the game page, the dictionary and the QR-code library from the app bundle.
/// - A WebSocket listener relays messages between the host screen (the web view in this app) and each phone.
///   The host is told when a phone connects (`open`), sends something (`data`) or leaves (`close`), each
///   tagged with a connection id (`cid`); the host addresses a phone by sending `{cid, d}`.
final class GameServer {
    static let shared = GameServer()
    static let httpPort: UInt16 = 8787
    static let wsPort: UInt16 = 8788

    private let queue = DispatchQueue(label: "wordstorm.server")
    private var http: NWListener?
    private var ws: NWListener?
    private var host: NWConnection?
    private var players: [Int: NWConnection] = [:]
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextId = 1

    func start() {
        queue.async {
            if self.http == nil { self.http = self.listen(Self.httpPort, webSocket: false) { self.http = nil } }
            if self.ws == nil { self.ws = self.listen(Self.wsPort, webSocket: true) { self.ws = nil } }
        }
    }

    private func listen(_ port: UInt16, webSocket: Bool, onStop: @escaping () -> Void) -> NWListener? {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if webSocket {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            params.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        guard let listener = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) else { return nil }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            if webSocket { self.accept(c) } else { c.start(queue: self.queue); self.readRequest(c, Data()) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                listener.cancel()
                onStop()
                self?.queue.asyncAfter(deadline: .now() + 1) { self?.start() }
            default: break
            }
        }
        listener.start(queue: queue)
        return listener
    }

    // MARK: - HTTP

    private func readRequest(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = soFar
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(c, String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || buffer.count > 65536 {
                c.cancel()
            } else {
                self.readRequest(c, buffer)
            }
        }
    }

    private func respond(_ c: NWConnection, _ head: String) {
        let requestLine = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        var path = requestLine.count > 1 ? String(requestLine[1]) : "/"
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        let name = path == "/" ? "index.html" : (path as NSString).lastPathComponent
        let types = ["index.html": "text/html; charset=utf-8", "words.txt": "text/plain; charset=utf-8",
                     "qrcode.min.js": "application/javascript; charset=utf-8"]

        var status = "404 Not Found", type = "text/plain; charset=utf-8", body = Data("Not found".utf8)
        if let contentType = types[name], let url = Bundle.main.url(forResource: name, withExtension: nil),
           var data = try? Data(contentsOf: url) {
            if name == "index.html" {
                // Tell the page it is running inside the app, and where phones can reach this device.
                let lan = Self.lanIP().map { "http://\($0):\(Self.httpPort)/" } ?? ""
                let script = "<script>window.WS_PORT=\(Self.wsPort);window.LAN_URL=\"\(lan)\";</script>"
                data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<!--NATIVE-->", with: script).utf8)
            }
            status = "200 OK"; type = contentType; body = data
        }
        var out = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: - WebSocket relay

    private func accept(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.dropped(c)
            default: break
            }
        }
        c.start(queue: queue)
        read(c)
    }

    private func read(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || meta == nil || meta?.opcode == .close {
                self.dropped(c); c.cancel(); return
            }
            if meta?.opcode == .text, let data,
               let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                self.handle(c, message)
            }
            self.read(c)
        }
    }

    private func handle(_ c: NWConnection, _ m: [String: Any]) {
        let key = ObjectIdentifier(c)
        if let role = m["role"] as? String {
            if role == "host" {
                // A new host screen replaces the old one. Phones reconnect by themselves and announce who they are.
                let old = host, oldPlayers = Array(players.values)
                host = c; players.removeAll(); ids.removeAll()
                if let old, old !== c { old.cancel() }
                oldPlayers.forEach { $0.cancel() }
            } else if let host {
                let id = nextId; nextId += 1
                players[id] = c; ids[key] = id
                send(host, ["cid": id, "ev": "open"])
                send(c, ["ev": "ready"])
            } else {
                send(c, ["ev": "nohost"])
            }
            return
        }
        if c === host {
            guard let cid = m["cid"] as? Int, let player = players[cid] else { return }
            if m["close"] as? Bool == true {
                players[cid] = nil; ids[ObjectIdentifier(player)] = nil; player.cancel()
            } else if let d = m["d"] {
                send(player, ["d": d])
            }
        } else if let id = ids[key], let host {
            send(host, ["cid": id, "ev": "data", "d": m])
        }
    }

    private func dropped(_ c: NWConnection) {
        let key = ObjectIdentifier(c)
        if c === host {
            host = nil
            let all = Array(players.values)
            players.removeAll(); ids.removeAll()
            all.forEach { $0.cancel() }
        } else if let id = ids[key] {
            ids[key] = nil; players[id] = nil
            if let host { send(host, ["cid": id, "ev": "close"]) }
        }
    }

    private func send(_ c: NWConnection, _ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        c.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: - Network address

    /// This device's address on the local network (Wi-Fi first), for the QR code phones scan.
    static func lanIP() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var fallback: String?
        var cursor = list
        while let item = cursor {
            let interface = item.pointee
            cursor = interface.ifa_next
            let flags = Int32(interface.ifa_flags)
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer), name = String(cString: interface.ifa_name)
            if name == "en0" { return ip }
            if fallback == nil, name.hasPrefix("en") { fallback = ip }
        }
        return fallback
    }
}
