import Foundation
import Network

/// A lightweight, 100% offline localhost HTTP server built on Apple's native Network.framework.
/// Serves the bundled WebAssembly + JS + HTML files on http://127.0.0.1:<port> so WKWebView
/// runs inside a Secure Context with full WebAssembly streaming, WebGL2/WebGPU, and IndexedDB support.
final class LocalAssetServer {
    private var listener: NWListener?
    private let rootDirectory: URL
    private let rootDirectoryPathWithSlash: String
    private let listenerQueue = DispatchQueue(label: "com.craftsuite.localserver.listener", qos: .userInteractive)
    private let connectionQueue = DispatchQueue(label: "com.craftsuite.localserver.connections", qos: .userInteractive, attributes: .concurrent)
    private(set) var port: UInt16 = 0
    private var isListening = false

    private static let streamChunkSize = 1024 * 1024 // 1 MB chunks to avoid Jetsam RAM spikes on large .wasm files

    init(rootDirectory: URL) {
        let standardized = rootDirectory.standardizedFileURL
        self.rootDirectory = standardized
        self.rootDirectoryPathWithSlash = standardized.path.hasSuffix("/") ? standardized.path : standardized.path + "/"
    }

    func start(preferredPort: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        listenerQueue.async { [weak self] in
            self?.startOnListenerQueue(preferredPort: preferredPort, completion: completion)
        }
    }

    /// Restarts the listener on the same port if iOS suspended/cancelled it while backgrounded.
    func restartIfNeeded(preferredPort: UInt16, completion: ((Result<UInt16, Error>) -> Void)? = nil) {
        listenerQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isListening, self.listener != nil {
                if let completion = completion {
                    let currentPort = self.port
                    DispatchQueue.main.async { completion(.success(currentPort)) }
                }
                return
            }
            self.startOnListenerQueue(preferredPort: preferredPort) { result in
                completion?(result)
            }
        }
    }

    func stop() {
        listenerQueue.async { [weak self] in
            self?.isListening = false
            self?.listener?.cancel()
            self?.listener = nil
        }
    }

    private func startOnListenerQueue(preferredPort: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        self.listener?.cancel()
        self.listener = nil
        self.isListening = false

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: preferredPort) ?? .any
            )

            let nwListener = try NWListener(using: params)
            self.listener = nwListener

            var didComplete = false
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.isListening = true
                    if !didComplete, let actualPort = nwListener.port?.rawValue {
                        didComplete = true
                        self.port = actualPort
                        DispatchQueue.main.async {
                            completion(.success(actualPort))
                        }
                    }
                case .failed(let error):
                    self.isListening = false
                    if !didComplete {
                        didComplete = true
                        nwListener.cancel()
                        if self.listener === nwListener {
                            self.listener = nil
                        }
                        // Fallback to any available ephemeral port if preferredPort is busy
                        if preferredPort != 0 {
                            self.startOnListenerQueue(preferredPort: 0, completion: completion)
                        } else {
                            DispatchQueue.main.async {
                                completion(.failure(error))
                            }
                        }
                    }
                case .cancelled:
                    self.isListening = false
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            nwListener.start(queue: listenerQueue)
        } catch {
            if preferredPort != 0 {
                startOnListenerQueue(preferredPort: 0, completion: completion)
            } else {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: connectionQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self = self, error == nil, let data = data, !data.isEmpty else {
                connection.cancel()
                return
            }

            let requestString = String(decoding: data, as: UTF8.self)
            let firstLine = requestString.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.components(separatedBy: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }

            let method = parts[0].uppercased()
            var rawPath = parts[1]
            if let queryIndex = rawPath.firstIndex(of: "?") {
                rawPath = String(rawPath[..<queryIndex])
            }
            let decodedPath = rawPath.removingPercentEncoding ?? rawPath
            let trimmedPath = decodedPath.hasPrefix("/") ? String(decodedPath.dropFirst()) : decodedPath
            let relativePath = trimmedPath.isEmpty ? "index.html" : trimmedPath

            var fileURL = self.rootDirectory.appendingPathComponent(relativePath).standardizedFileURL
            // Prevent directory traversal outside rootDirectory (require trailing slash boundary)
            let isInsideRoot = fileURL.path == self.rootDirectory.path || fileURL.path.hasPrefix(self.rootDirectoryPathWithSlash)
            guard isInsideRoot else {
                self.sendDataResponse(
                    connection: connection,
                    status: "403 Forbidden",
                    mimeType: "text/plain",
                    body: Data("Forbidden".utf8),
                    headOnly: method == "HEAD"
                )
                return
            }

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), isDir.boolValue {
                fileURL = fileURL.appendingPathComponent("index.html").standardizedFileURL
            }

            if !FileManager.default.fileExists(atPath: fileURL.path) {
                let fallbackURL = self.rootDirectory.appendingPathComponent((relativePath as NSString).lastPathComponent).standardizedFileURL
                if fallbackURL.path.hasPrefix(self.rootDirectoryPathWithSlash),
                   FileManager.default.fileExists(atPath: fallbackURL.path, isDirectory: &isDir),
                   !isDir.boolValue {
                    fileURL = fallbackURL
                }
            }

            if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir),
               !isDir.boolValue,
               let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let fileSizeNumber = attrs[.size] as? NSNumber {
                let fileSize = fileSizeNumber.uint64Value
                let mime = Self.mimeType(for: fileURL.pathExtension)
                if method == "HEAD" {
                    self.sendHeadersOnly(connection: connection, status: "200 OK", mimeType: mime, contentLength: fileSize)
                } else {
                    self.streamFileResponse(connection: connection, fileURL: fileURL, fileSize: fileSize, mimeType: mime)
                }
            } else {
                self.sendDataResponse(
                    connection: connection,
                    status: "404 Not Found",
                    mimeType: "text/plain",
                    body: Data("Not Found".utf8),
                    headOnly: method == "HEAD"
                )
            }
        }
    }

    private func buildHeaders(status: String, mimeType: String, contentLength: UInt64) -> Data {
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(mimeType)",
            "Content-Length: \(contentLength)",
            "Access-Control-Allow-Origin: *",
            "Cache-Control: no-cache",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")
        return Data(headers.utf8)
    }

    private func sendHeadersOnly(connection: NWConnection, status: String, mimeType: String, contentLength: UInt64) {
        let headerData = buildHeaders(status: status, mimeType: mimeType, contentLength: contentLength)
        connection.send(
            content: headerData,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { error in
                if error != nil {
                    connection.cancel()
                }
            }
        )
    }

    private func sendDataResponse(connection: NWConnection, status: String, mimeType: String, body: Data, headOnly: Bool) {
        var payload = buildHeaders(status: status, mimeType: mimeType, contentLength: UInt64(body.count))
        if !headOnly {
            payload.append(body)
        }
        connection.send(
            content: payload,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { error in
                if error != nil {
                    connection.cancel()
                }
            }
        )
    }

    private func streamFileResponse(connection: NWConnection, fileURL: URL, fileSize: UInt64, mimeType: String) {
        guard let fileHandle = try? FileHandle(forReadingFrom: fileURL) else {
            sendDataResponse(connection: connection, status: "500 Internal Server Error", mimeType: "text/plain", body: Data("Read Error".utf8), headOnly: false)
            return
        }

        let headerData = buildHeaders(status: "200 OK", mimeType: mimeType, contentLength: fileSize)
        if fileSize == 0 {
            try? fileHandle.close()
            connection.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if error != nil {
                    connection.cancel()
                }
            })
            return
        }

        // On TCP, each send() chunk must use isComplete: true with .defaultMessage so .contentProcessed fires
        // immediately while keeping the TCP stream open; only the final chunk uses .finalMessage (TCP FIN).
        connection.send(content: headerData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            self?.sendNextFileChunk(connection: connection, fileHandle: fileHandle, remaining: fileSize)
        })
    }

    private func sendNextFileChunk(connection: NWConnection, fileHandle: FileHandle, remaining: UInt64) {
        if remaining == 0 {
            try? fileHandle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            return
        }

        let toRead = Int(min(UInt64(Self.streamChunkSize), remaining))
        let chunk: Data?
        do {
            chunk = try fileHandle.read(upToCount: toRead)
        } catch {
            try? fileHandle.close()
            connection.cancel()
            return
        }

        guard let data = chunk, !data.isEmpty else {
            try? fileHandle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            return
        }

        let nextRemaining = remaining > UInt64(data.count) ? remaining - UInt64(data.count) : 0
        let isFinal = (nextRemaining == 0)
        connection.send(
            content: data,
            contentContext: isFinal ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                if error != nil {
                    try? fileHandle.close()
                    connection.cancel()
                    return
                }
                if isFinal {
                    try? fileHandle.close()
                    return
                }
                self?.sendNextFileChunk(connection: connection, fileHandle: fileHandle, remaining: nextRemaining)
            }
        )
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "onnx": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
