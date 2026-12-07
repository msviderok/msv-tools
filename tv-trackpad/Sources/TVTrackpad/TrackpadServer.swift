import CryptoKit
import Foundation
import Network

final class TrackpadServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.msv.tv-trackpad.server", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: ClientConnection] = [:]
    private let authToken: String
    private let port: UInt16

    var onClientCountChanged: (@Sendable (Int) -> Void)?
    var onLockStateChanged: (@Sendable (Bool) -> Void)?
    var onReady: (@Sendable (UInt16) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    init(port: UInt16 = 8765, authToken: String) {
        self.port = port
        self.authToken = authToken
    }

    func start() {
        queue.async { [weak self] in
            self?.startListener()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values {
                client.close()
            }
            self.clients.removeAll()
            self.listener?.cancel()
            self.listener = nil
            self.onClientCountChanged?(0)
        }
    }

    func broadcastStatus() {
        queue.async { [weak self] in
            guard let self else { return }
            let json = self.buildStatusJSON()
            for client in self.clients.values where client.isWebSocket {
                client.sendWebSocketText(json)
            }
        }
    }

    private func startListener() {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        do {
            let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
            let listener = try NWListener(using: params, on: nwPort)
            let serviceName = Host.current().localizedName ?? "TVTrackpad"
            listener.service = NWListener.Service(name: serviceName, type: "_http._tcp")

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = listener.port?.rawValue ?? self.port
                    self.onReady?(actualPort)
                case .failed(let err):
                    self.onError?(err.localizedDescription)
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] nwConn in
                self?.accept(nwConn)
            }

            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    private func accept(_ nwConn: NWConnection) {
        let client = ClientConnection(
            connection: nwConn,
            queue: queue,
            authToken: authToken,
            statusProvider: { [weak self] in self?.buildStatusJSON() ?? "{}" },
            onWebSocketOpened: { [weak self] in
                guard let self else { return }
                let wsCount = self.clients.values.filter(\.isWebSocket).count
                self.onClientCountChanged?(wsCount)
            },
            onLockChanged: { [weak self] locked in
                self?.onLockStateChanged?(locked)
                self?.broadcastStatus()
            },
            onClosed: { [weak self] id in
                guard let self else { return }
                self.clients.removeValue(forKey: id)
                let wsCount = self.clients.values.filter(\.isWebSocket).count
                self.onClientCountChanged?(wsCount)
            }
        )
        clients[ObjectIdentifier(client)] = client
        client.start()
    }

    private func buildStatusJSON() -> String {
        let info = DisplayManager.shared.currentInfo()
        let payload: [String: Any] = [
            "type": "status",
            "hasExternalDisplay": info.hasExternalDisplay,
            "externalDisplayName": info.externalDisplayName,
            "lockedToTV": InputController.shared.isLockedToTV,
            "naturalScroll": InputController.isNaturalScrollEnabled(),
            "accessibilityGranted": InputController.isAccessibilityGranted()
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }
}

// MARK: - ClientConnection (HTTP + RFC 6455 WebSocket)

private final class ClientConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let authToken: String
    private let statusProvider: () -> String
    private let onWebSocketOpened: () -> Void
    private let onLockChanged: (Bool) -> Void
    private let onClosed: (ObjectIdentifier) -> Void

    private var buffer = Data()
    private(set) var isWebSocket = false
    private var closed = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        authToken: String,
        statusProvider: @escaping () -> String,
        onWebSocketOpened: @escaping () -> Void,
        onLockChanged: @escaping (Bool) -> Void,
        onClosed: @escaping (ObjectIdentifier) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.authToken = authToken
        self.statusProvider = statusProvider
        self.onWebSocketOpened = onWebSocketOpened
        self.onLockChanged = onLockChanged
        self.onClosed = onClosed
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.cleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
    }

    private func cleanup() {
        guard !closed else { return }
        closed = true
        onClosed(ObjectIdentifier(self))
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if self.isWebSocket {
                    self.processWebSocketFrames()
                } else {
                    self.processHTTPRequest()
                }
            }
            if isComplete || error != nil {
                self.close()
                self.cleanup()
            } else if !self.closed {
                self.receiveLoop()
            }
        }
    }

    // MARK: - HTTP Handling

    private func processHTTPRequest() {
        guard let headerEndRange = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
        let headerData = buffer.subdata(in: 0..<headerEndRange.lowerBound)
        buffer.removeSubrange(0..<headerEndRange.upperBound)

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            sendHTTP(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8))
            return
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }

        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let urlComponents = URLComponents(string: "http://localhost" + target)
        let path = urlComponents?.path ?? "/"
        let queryItems = urlComponents?.queryItems ?? []

        // WebSocket Upgrade
        if path == "/ws", headers["upgrade"]?.lowercased() == "websocket", let wsKey = headers["sec-websocket-key"] {
            let token = queryItems.first(where: { $0.name == "token" })?.value
            guard token == authToken else {
                sendHTTP(status: "401 Unauthorized", contentType: "text/plain", body: Data("Unauthorized".utf8))
                return
            }

            let acceptSeed = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            let hash = Insecure.SHA1.hash(data: Data(acceptSeed.utf8))
            let acceptKey = Data(hash).base64EncodedString()

            let response =
                "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(acceptKey)\r\n\r\n"

            isWebSocket = true
            connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.onWebSocketOpened()
                self.sendWebSocketText(self.statusProvider())
                if !self.buffer.isEmpty {
                    self.processWebSocketFrames()
                }
            })
            return
        }

        // Static Web Assets
        serveStaticFile(path: path)
    }

    private func serveStaticFile(path: String) {
        let filename: String
        switch path {
        case "/", "/index.html": filename = "index.html"
        case "/app.js": filename = "app.js"
        case "/styles.css": filename = "styles.css"
        case "/manifest.json": filename = "manifest.json"
        default:
            sendHTTP(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
            return
        }

        guard let fileURL = Self.resolveWebResource(filename),
              let data = try? Data(contentsOf: fileURL) else {
            sendHTTP(status: "404 Not Found", contentType: "text/plain", body: Data("Missing asset: \(filename)".utf8))
            return
        }

        let mime: String
        switch (filename as NSString).pathExtension {
        case "html": mime = "text/html; charset=utf-8"
        case "js": mime = "application/javascript; charset=utf-8"
        case "css": mime = "text/css; charset=utf-8"
        case "json": mime = "application/manifest+json; charset=utf-8"
        default: mime = "application/octet-stream"
        }

        sendHTTP(status: "200 OK", contentType: mime, body: data)
    }

    private static func resolveWebResource(_ filename: String) -> URL? {
        if let appRes = Bundle.main.resourceURL?.appendingPathComponent("Web").appendingPathComponent(filename),
           FileManager.default.fileExists(atPath: appRes.path) {
            return appRes
        }
        if let modRes = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Web") {
            return modRes
        }
        return nil
    }

    private func sendHTTP(status: String, contentType: String, body: Data) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-cache\r\n"
        header += "Connection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.close()
            self?.cleanup()
        })
    }

    // MARK: - WebSocket Frame Parser

    private func processWebSocketFrames() {
        while buffer.count >= 2 {
            let b0 = buffer[0]
            let b1 = buffer[1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            var offset = 2

            if payloadLen == 126 {
                guard buffer.count >= 4 else { return }
                payloadLen = UInt64(buffer[2]) << 8 | UInt64(buffer[3])
                offset = 4
            } else if payloadLen == 127 {
                guard buffer.count >= 10 else { return }
                var len: UInt64 = 0
                for i in 0..<8 {
                    len = (len << 8) | UInt64(buffer[2 + i])
                }
                payloadLen = len
                offset = 10
            }

            let maskLen = masked ? 4 : 0
            let totalLen = offset + maskLen + Int(payloadLen)
            guard buffer.count >= totalLen else { return }

            var payload = Data(count: Int(payloadLen))
            if masked {
                let m0 = buffer[offset]
                let m1 = buffer[offset + 1]
                let m2 = buffer[offset + 2]
                let m3 = buffer[offset + 3]
                let mask = [m0, m1, m2, m3]
                let start = offset + 4
                for i in 0..<Int(payloadLen) {
                    payload[i] = buffer[start + i] ^ mask[i & 3]
                }
            } else {
                payload = buffer.subdata(in: offset..<totalLen)
            }

            buffer.removeSubrange(0..<totalLen)

            switch opcode {
            case 0x02: // Binary
                handleBinaryCommand(payload)
            case 0x08: // Close
                close()
                cleanup()
                return
            case 0x09: // Ping
                sendWebSocketFrame(opcode: 0x0A, payload: payload)
            default:
                break
            }
        }
    }

    func sendWebSocketText(_ text: String) {
        sendWebSocketFrame(opcode: 0x01, payload: Data(text.utf8))
    }

    private func sendWebSocketBinary(_ data: Data) {
        sendWebSocketFrame(opcode: 0x02, payload: data)
    }

    private func sendWebSocketFrame(opcode: UInt8, payload: Data) {
        guard !closed else { return }
        var frame = Data()
        frame.append(0x80 | opcode)
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= 65535 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    // MARK: - Binary Protocol Dispatch

    private func handleBinaryCommand(_ data: Data) {
        guard let opcode = data.first else { return }
        switch opcode {
        case 0x01: // MOVE (5 bytes: [0x01, dx_hi, dx_lo, dy_hi, dy_lo])
            guard data.count >= 5 else { return }
            let dx = Int16(bitPattern: UInt16(data[1]) << 8 | UInt16(data[2]))
            let dy = Int16(bitPattern: UInt16(data[3]) << 8 | UInt16(data[4]))
            InputController.shared.moveBy(dxQuarterPx: dx, dyQuarterPx: dy)

        case 0x02: // CLICK (2 bytes)
            guard data.count >= 2 else { return }
            InputController.shared.click(button: data[1])

        case 0x03: // BUTTON_DOWN (2 bytes)
            guard data.count >= 2 else { return }
            InputController.shared.buttonDown(button: data[1])

        case 0x04: // BUTTON_UP (2 bytes)
            guard data.count >= 2 else { return }
            InputController.shared.buttonUp(button: data[1])

        case 0x05: // SCROLL (5 bytes)
            guard data.count >= 5 else { return }
            let dx = Int16(bitPattern: UInt16(data[1]) << 8 | UInt16(data[2]))
            let dy = Int16(bitPattern: UInt16(data[3]) << 8 | UInt16(data[4]))
            InputController.shared.scroll(dx: dx, dy: dy)

        case 0x06: // GESTURE (2 bytes)
            guard data.count >= 2 else { return }
            InputController.shared.performGesture(data[1])

        case 0x07: // MEDIA (2 bytes)
            guard data.count >= 2 else { return }
            InputController.shared.performMedia(data[1])

        case 0x08: // KEY (3 bytes)
            guard data.count >= 3 else { return }
            InputController.shared.sendKey(keyCode: data[1], modifiers: data[2])

        case 0x09: // TEXT (1 + N bytes)
            if data.count > 1, let str = String(data: data.dropFirst(), encoding: .utf8) {
                InputController.shared.typeText(str)
            }

        case 0x0A: // DISPLAY (2 bytes)
            guard data.count >= 2 else { return }
            switch data[1] {
            case 1:
                InputController.shared.jumpToTV()
            case 2:
                InputController.shared.setLockedToTV(true)
                onLockChanged(true)
            case 3:
                InputController.shared.setLockedToTV(false)
                onLockChanged(false)
            case 4:
                InputController.shared.jumpToBuiltIn()
            default:
                break
            }

        case 0x0B: // PING -> PONG
            sendWebSocketBinary(Data([0x0B]))

        default:
            break
        }
    }
}
