import Foundation
import Network

/// A lightweight, 100% offline localhost HTTP server built on Apple's native Network.framework.
/// Serves the bundled (or OTA-updated) WebAssembly + JS + HTML files on http://127.0.0.1:<port>
/// so WKWebView runs inside a Secure Context with full WebAssembly streaming, WebGL2/WebGPU, and IndexedDB support.
/// Also handles direct binary streaming exports (POST /__craft_export) and Files app Open-In inbox (GET /__craft_inbox/<id>).
final class LocalAssetServer {
    static let shared = LocalAssetServer()
    private static let poolLock = NSLock()
    private static var serverPool: [String: LocalAssetServer] = [:]

    /// Returns a dedicated LocalAssetServer instance per app ID so All-in-One mode gives every
    /// app its own isolated localhost origin (IndexedDB/localStorage) and supports multi-window Stage Manager.
    static func server(for appId: String) -> LocalAssetServer {
        poolLock.lock()
        defer { poolLock.unlock() }
        if let existing = serverPool[appId] {
            return existing
        }
        let created = LocalAssetServer()
        serverPool[appId] = created
        return created
    }

    private var listener: NWListener?
    private let stateLock = NSLock()
    private var rootDirectory: URL?
    private var rootDirectoryPathWithSlash: String = ""
    private var inboxFiles: [String: (filename: String, url: URL)] = [:]
    private let listenerQueue = DispatchQueue(label: "com.craftsuite.localserver.listener", qos: .userInteractive)
    private let connectionQueue = DispatchQueue(label: "com.craftsuite.localserver.connections", qos: .userInteractive, attributes: .concurrent)
    private(set) var port: UInt16 = 0
    private var isListening = false

    /// Called on the main thread when a binary export finishes streaming to disk.
    var onExportedFile: ((URL, URL) -> Void)?

    private static let streamChunkSize = 1024 * 1024 // 1 MB chunks to avoid Jetsam RAM spikes on large .wasm files
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    private init() {}

    func setRootDirectory(_ url: URL) {
        let standardized = url.standardizedFileURL
        let withSlash = standardized.path.hasSuffix("/") ? standardized.path : standardized.path + "/"
        stateLock.lock()
        self.rootDirectory = standardized
        self.rootDirectoryPathWithSlash = withSlash
        stateLock.unlock()
    }

    private func currentRoot() -> (URL, String)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let root = rootDirectory else { return nil }
        return (root, rootDirectoryPathWithSlash)
    }

    /// Registers an incoming external file (from iPadOS Files "Open In...") so the WebView can fetch it cleanly over localhost.
    func registerInboxFile(url: URL, filename: String) -> String {
        let id = UUID().uuidString
        stateLock.lock()
        inboxFiles[id] = (filename: filename, url: url)
        stateLock.unlock()
        return id
    }

    func removeInboxFile(id: String) {
        stateLock.lock()
        let entry = inboxFiles.removeValue(forKey: id)
        stateLock.unlock()
        if let fileURL = entry?.url {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func lookupInboxFile(id: String) -> (filename: String, url: URL)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return inboxFiles[id]
    }

    func startIfNeeded(rootDirectory: URL, preferredPort: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        setRootDirectory(rootDirectory)
        listenerQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isListening, self.listener != nil, self.port != 0 {
                let activePort = self.port
                DispatchQueue.main.async { completion(.success(activePort)) }
                return
            }
            self.startOnListenerQueue(preferredPort: preferredPort, completion: completion)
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

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: connectionQueue)
        receiveRequestHeaders(connection: connection, buffer: Data())
    }

    private func receiveRequestHeaders(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
            guard let self = self, error == nil else {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let chunk = data, !chunk.isEmpty {
                accumulated.append(chunk)
            }

            if let headerRange = accumulated.range(of: Self.headerTerminator) {
                let headerData = Data(accumulated[..<headerRange.lowerBound])
                let initialBody = Data(accumulated[headerRange.upperBound...])
                self.dispatchRequest(connection: connection, headerData: headerData, initialBody: initialBody)
                return
            }

            if isComplete || accumulated.count > 65536 {
                connection.cancel()
                return
            }
            self.receiveRequestHeaders(connection: connection, buffer: accumulated)
        }
    }

    private func dispatchRequest(connection: NWConnection, headerData: Data, initialBody: Data) {
        let headerString = String(decoding: headerData, as: UTF8.self)
        let lines = headerString.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }

        let method = parts[0].uppercased()
        let fullTarget = parts[1]
        var rawPath = fullTarget
        var queryString = ""
        if let queryIndex = fullTarget.firstIndex(of: "?") {
            rawPath = String(fullTarget[..<queryIndex])
            queryString = String(fullTarget[fullTarget.index(after: queryIndex)...])
        }

        // Parse HTTP headers (case-insensitive)
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        // Handle CORS preflight for local bridge endpoints
        if method == "OPTIONS" {
            let preflight = [
                "HTTP/1.1 204 No Content",
                "Access-Control-Allow-Origin: *",
                "Access-Control-Allow-Methods: GET, HEAD, POST, OPTIONS",
                "Access-Control-Allow-Headers: Content-Type",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")
            connection.send(content: Data(preflight.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            return
        }

        // Handle streaming binary export: POST /__craft_export?name=<filename>
        if method == "POST" && rawPath == "/__craft_export" {
            let contentLength = UInt64(headers["content-length"] ?? "0") ?? 0
            let filename = Self.queryParam("name", in: queryString) ?? "export"
            if headers["expect"]?.lowercased().contains("100-continue") == true {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
            handleStreamingExport(connection: connection, filename: filename, contentLength: contentLength, initialBody: initialBody)
            return
        }

        // Handle incoming Files app "Open In..." file: GET /__craft_inbox/<id>
        if rawPath.hasPrefix("/__craft_inbox/") {
            let id = String(rawPath.dropFirst("/__craft_inbox/".count))
            if let entry = lookupInboxFile(id: id),
               let attrs = try? FileManager.default.attributesOfItem(atPath: entry.url.path),
               let fileSizeNumber = attrs[.size] as? NSNumber {
                let mime = Self.mimeType(for: entry.url.pathExtension)
                if method == "HEAD" {
                    sendHeadersOnly(connection: connection, status: "200 OK", mimeType: mime, contentLength: fileSizeNumber.uint64Value)
                } else {
                    streamFileResponse(connection: connection, fileURL: entry.url, fileSize: fileSizeNumber.uint64Value, mimeType: mime)
                }
            } else {
                sendDataResponse(connection: connection, status: "404 Not Found", mimeType: "text/plain", body: Data("Not Found".utf8), headOnly: method == "HEAD")
            }
            return
        }

        // Standard static file serving from active web root
        guard let (rootDir, rootPathWithSlash) = currentRoot() else {
            sendDataResponse(connection: connection, status: "503 Service Unavailable", mimeType: "text/plain", body: Data("Server Not Ready".utf8), headOnly: method == "HEAD")
            return
        }

        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let trimmedPath = decodedPath.hasPrefix("/") ? String(decodedPath.dropFirst()) : decodedPath
        let relativePath = trimmedPath.isEmpty ? "index.html" : trimmedPath

        var fileURL = rootDir.appendingPathComponent(relativePath).standardizedFileURL
        let isInsideRoot = fileURL.path == rootDir.path || fileURL.path.hasPrefix(rootPathWithSlash)
        guard isInsideRoot else {
            sendDataResponse(connection: connection, status: "403 Forbidden", mimeType: "text/plain", body: Data("Forbidden".utf8), headOnly: method == "HEAD")
            return
        }

        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), isDir.boolValue {
            fileURL = fileURL.appendingPathComponent("index.html").standardizedFileURL
        }

        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let fallbackURL = rootDir.appendingPathComponent((relativePath as NSString).lastPathComponent).standardizedFileURL
            if fallbackURL.path.hasPrefix(rootPathWithSlash),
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
                sendHeadersOnly(connection: connection, status: "200 OK", mimeType: mime, contentLength: fileSize)
            } else {
                streamFileResponse(connection: connection, fileURL: fileURL, fileSize: fileSize, mimeType: mime)
            }
        } else {
            sendDataResponse(connection: connection, status: "404 Not Found", mimeType: "text/plain", body: Data("Not Found".utf8), headOnly: method == "HEAD")
        }
    }

    // MARK: - Streaming Binary Export (Zero Base64 Overhead)

    private func handleStreamingExport(connection: NWConnection, filename: String, contentLength: UInt64, initialBody: Data) {
        let safeName = filename.isEmpty ? "Untitled" : (filename as NSString).lastPathComponent
        let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("craft-export-\(UUID().uuidString)", isDirectory: true)
        let fileURL = exportDir.appendingPathComponent(safeName)

        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: fileURL)

            var written: UInt64 = 0
            if !initialBody.isEmpty {
                let toWrite = contentLength > 0 ? Data(initialBody.prefix(Int(min(UInt64(initialBody.count), contentLength)))) : initialBody
                try handle.write(contentsOf: toWrite)
                written += UInt64(toWrite.count)
            }

            if contentLength == 0 || written >= contentLength {
                try? handle.close()
                finishStreamingExport(connection: connection, exportDir: exportDir, fileURL: fileURL)
            } else {
                receiveExportBody(connection: connection, handle: handle, exportDir: exportDir, fileURL: fileURL, remaining: contentLength - written)
            }
        } catch {
            try? FileManager.default.removeItem(at: exportDir)
            sendDataResponse(connection: connection, status: "500 Internal Server Error", mimeType: "application/json", body: Data("{\"ok\":false}".utf8), headOnly: false)
        }
    }

    private func receiveExportBody(connection: NWConnection, handle: FileHandle, exportDir: URL, fileURL: URL, remaining: UInt64) {
        let maxRead = Int(min(UInt64(262144), remaining))
        connection.receive(minimumIncompleteLength: 1, maximumLength: maxRead) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                try? handle.close()
                try? FileManager.default.removeItem(at: exportDir)
                connection.cancel()
                return
            }
            if error != nil {
                try? handle.close()
                try? FileManager.default.removeItem(at: exportDir)
                connection.cancel()
                return
            }
            var nextRemaining = remaining
            if let chunk = data, !chunk.isEmpty {
                do {
                    try handle.write(contentsOf: chunk)
                    nextRemaining = remaining > UInt64(chunk.count) ? remaining - UInt64(chunk.count) : 0
                } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: exportDir)
                    self.sendDataResponse(connection: connection, status: "500 Internal Server Error", mimeType: "application/json", body: Data("{\"ok\":false}".utf8), headOnly: false)
                    return
                }
            }
            if nextRemaining == 0 || isComplete {
                try? handle.close()
                self.finishStreamingExport(connection: connection, exportDir: exportDir, fileURL: fileURL)
            } else {
                self.receiveExportBody(connection: connection, handle: handle, exportDir: exportDir, fileURL: fileURL, remaining: nextRemaining)
            }
        }
    }

    private func finishStreamingExport(connection: NWConnection, exportDir: URL, fileURL: URL) {
        sendDataResponse(connection: connection, status: "200 OK", mimeType: "application/json", body: Data("{\"ok\":true}".utf8), headOnly: false)
        DispatchQueue.main.async { [weak self] in
            self?.onExportedFile?(exportDir, fileURL)
        }
    }

    // MARK: - Static File Streaming Responses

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

        // On TCP, each send() chunk uses isComplete: true with .defaultMessage so .contentProcessed fires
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

    private static func queryParam(_ name: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && String(kv[0]) == name {
                let raw = String(kv[1]).replacingOccurrences(of: "+", with: " ")
                return raw.removingPercentEncoding ?? raw
            }
        }
        return nil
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
        case "bmp": return "image/bmp"
        case "ico": return "image/x-icon"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "pdf": return "application/pdf"
        case "gltf": return "model/gltf+json"
        case "glb": return "model/gltf-binary"
        case "onnx", "sbs", "sbsar", "hdr", "exr", "obj": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
