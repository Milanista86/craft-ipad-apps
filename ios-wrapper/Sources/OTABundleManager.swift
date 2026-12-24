import Foundation
import CryptoKit

/// Manages zero-PC Over-The-Air (OTA) offline web bundle downloads & updates.
/// Supports both:
/// - Standalone single-app .ipa mode (stores OTA override in Application Support/CraftLiveBundle/www)
/// - All-in-One ArtCraft Studio mode (stores each app in Application Support/CraftLiveBundle/<appSlug>/www)
final class OTABundleManager {
    struct RemoteFileEntry: Codable {
        let path: String
        let size: Int64
        let sha256: String
    }

    struct RemoteVersionManifest: Codable {
        let appId: String
        let appName: String
        let version: String
        let buildId: String
        let files: [RemoteFileEntry]
    }

    struct LocalMeta: Codable {
        let version: String
        let buildId: String
        let bundledAppVersion: String
    }

    enum UpdateCheckResult {
        case upToDate(currentVersion: String)
        case updateAvailable(currentVersion: String, manifest: RemoteVersionManifest)
        case failed(String)
    }

    static let shared = OTABundleManager()

    private let basePagesURL = "https://milanista86.github.io/craft-ipad-apps"
    private let fileManager = FileManager.default
    private let workQueue = DispatchQueue(label: "com.craftsuite.ota.manager", qos: .utility)

    private var baseLiveDir: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("CraftLiveBundle", isDirectory: true)
    }

    private func containerDir(for appSlug: String, namespaced: Bool) -> URL {
        if namespaced {
            return baseLiveDir.appendingPathComponent(appSlug, isDirectory: true)
        }
        return baseLiveDir
    }

    private func wwwDir(for appSlug: String, namespaced: Bool) -> URL {
        containerDir(for: appSlug, namespaced: namespaced).appendingPathComponent("www", isDirectory: true)
    }

    private func stagingDir(for appSlug: String, namespaced: Bool) -> URL {
        containerDir(for: appSlug, namespaced: namespaced).appendingPathComponent("staging", isDirectory: true)
    }

    private func metaFileURL(for appSlug: String, namespaced: Bool) -> URL {
        containerDir(for: appSlug, namespaced: namespaced).appendingPathComponent("meta.json")
    }

    var bundledAppVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CraftUpstreamVersion") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
    }

    func activeVersion(for appSlug: String, namespaced: Bool) -> String {
        if let meta = readLocalMeta(appSlug: appSlug, namespaced: namespaced),
           isLiveBundleValid(meta: meta, appSlug: appSlug, namespaced: namespaced) {
            return meta.version
        }
        return namespaced ? "0.0.0" : bundledAppVersion
    }

    func activeBuildId(for appSlug: String, namespaced: Bool) -> String? {
        if let meta = readLocalMeta(appSlug: appSlug, namespaced: namespaced),
           isLiveBundleValid(meta: meta, appSlug: appSlug, namespaced: namespaced) {
            return meta.buildId
        }
        return nil
    }

    func isOfflineBundleInstalled(appSlug: String) -> Bool {
        let indexPath = wwwDir(for: appSlug, namespaced: true).appendingPathComponent("index.html").path
        return fileManager.fileExists(atPath: indexPath) && readLocalMeta(appSlug: appSlug, namespaced: true) != nil
    }

    func installedVersion(appSlug: String) -> String? {
        guard isOfflineBundleInstalled(appSlug: appSlug) else { return nil }
        return readLocalMeta(appSlug: appSlug, namespaced: true)?.version
    }

    func offlineWebRoot(appSlug: String) -> URL? {
        guard isOfflineBundleInstalled(appSlug: appSlug) else { return nil }
        return wwwDir(for: appSlug, namespaced: true)
    }

    func installedSizeBytes(appSlug: String) -> Int64 {
        let dir = wwwDir(for: appSlug, namespaced: true)
        guard let enumerator = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func deleteOfflineBundle(appSlug: String) {
        try? fileManager.removeItem(at: containerDir(for: appSlug, namespaced: true))
    }

    /// Standalone mode helper: returns either verified OTA www or immutable bundled www inside .ipa.
    func activeWebRoot(appSlug: String, bundledWWW: URL) -> URL {
        if let meta = readLocalMeta(appSlug: appSlug, namespaced: false) {
            if isLiveBundleValid(meta: meta, appSlug: appSlug, namespaced: false) {
                return wwwDir(for: appSlug, namespaced: false)
            } else {
                try? fileManager.removeItem(at: wwwDir(for: appSlug, namespaced: false))
                try? fileManager.removeItem(at: metaFileURL(for: appSlug, namespaced: false))
            }
        }
        return bundledWWW
    }

    func shouldRunBackgroundCheck(for appSlug: String) -> Bool {
        let key = "com.craftsuite.ota.lastCheck.\(appSlug)"
        let last = UserDefaults.standard.double(forKey: key)
        let now = Date().timeIntervalSince1970
        return (now - last) > (12 * 3600)
    }

    func markBackgroundCheckDone(for appSlug: String) {
        let key = "com.craftsuite.ota.lastCheck.\(appSlug)"
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
    }

    func fetchRemoteManifest(appSlug: String, completion: @escaping (Result<RemoteVersionManifest, Error>) -> Void) {
        let urlString = "\(basePagesURL)/\(appSlug)/version.json?t=\(Int(Date().timeIntervalSince1970))"
        guard let url = URL(string: urlString) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "CraftOTA", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid update URL"])))
            }
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)

        session.dataTask(with: url) { data, response, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "CraftOTA", code: code, userInfo: [NSLocalizedDescriptionKey: "Update server returned HTTP \(code)"])))
                }
                return
            }
            do {
                let manifest = try JSONDecoder().decode(RemoteVersionManifest.self, from: data)
                DispatchQueue.main.async { completion(.success(manifest)) }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "CraftOTA", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not parse update manifest"])))
                }
            }
        }.resume()
    }

    func checkForUpdate(appSlug: String, namespaced: Bool, completion: @escaping (UpdateCheckResult) -> Void) {
        fetchRemoteManifest(appSlug: appSlug) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                completion(.failed(error.localizedDescription))
            case .success(let manifest):
                let currentVer = self.activeVersion(for: appSlug, namespaced: namespaced)
                let currentBuild = self.activeBuildId(for: appSlug, namespaced: namespaced)
                let cmp = Self.compareVersions(manifest.version, currentVer)
                let isNewer = (cmp > 0) || (cmp == 0 && currentBuild != nil && manifest.buildId != currentBuild)
                if isNewer {
                    completion(.updateAvailable(currentVersion: currentVer, manifest: manifest))
                } else {
                    completion(.upToDate(currentVersion: currentVer))
                }
            }
        }
    }

    /// Downloads every file in `manifest` into a staging folder, verifies every file's SHA-256,
    /// and atomically activates the offline bundle.
    func installUpdate(
        appSlug: String,
        namespaced: Bool,
        manifest: RemoteVersionManifest,
        progress: @escaping (Int, Int, String) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let container = self.containerDir(for: appSlug, namespaced: namespaced)
            let staging = self.stagingDir(for: appSlug, namespaced: namespaced)
            let targetWWW = self.wwwDir(for: appSlug, namespaced: namespaced)
            let targetMeta = self.metaFileURL(for: appSlug, namespaced: namespaced)

            do {
                try self.fileManager.createDirectory(at: container, withIntermediateDirectories: true)
                try? self.fileManager.removeItem(at: staging)
                try self.fileManager.createDirectory(at: staging, withIntermediateDirectories: true)

                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 600
                let session = URLSession(configuration: config)

                let total = manifest.files.count
                for (index, entry) in manifest.files.enumerated() {
                    let cleanRel = entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    guard !cleanRel.isEmpty, !cleanRel.contains("..") else {
                        throw NSError(domain: "CraftOTA", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid file path in manifest"])
                    }

                    DispatchQueue.main.async {
                        progress(index + 1, total, cleanRel)
                    }

                    guard let encodedPath = cleanRel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let fileURL = URL(string: "\(self.basePagesURL)/\(appSlug)/\(encodedPath)") else {
                        throw NSError(domain: "CraftOTA", code: 11, userInfo: [NSLocalizedDescriptionKey: "Invalid URL for \(cleanRel)"])
                    }

                    let downloadedTempURL = try self.downloadSync(session: session, url: fileURL)
                    defer { try? self.fileManager.removeItem(at: downloadedTempURL) }

                    let computedHash = try self.sha256OfFile(at: downloadedTempURL)
                    guard computedHash.lowercased() == entry.sha256.lowercased() else {
                        throw NSError(
                            domain: "CraftOTA",
                            code: 12,
                            userInfo: [NSLocalizedDescriptionKey: "Integrity check failed for \(cleanRel)"]
                        )
                    }

                    let destURL = staging.appendingPathComponent(cleanRel)
                    try self.fileManager.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try self.fileManager.moveItem(at: downloadedTempURL, to: destURL)
                }

                let stagedIndex = staging.appendingPathComponent("index.html")
                guard self.fileManager.fileExists(atPath: stagedIndex.path) else {
                    throw NSError(domain: "CraftOTA", code: 13, userInfo: [NSLocalizedDescriptionKey: "Downloaded bundle missing index.html"])
                }

                if self.fileManager.fileExists(atPath: targetWWW.path) {
                    _ = try self.fileManager.replaceItemAt(targetWWW, withItemAt: staging)
                } else {
                    try self.fileManager.moveItem(at: staging, to: targetWWW)
                }

                let meta = LocalMeta(
                    version: manifest.version,
                    buildId: manifest.buildId,
                    bundledAppVersion: namespaced ? manifest.version : self.bundledAppVersion
                )
                let metaData = try JSONEncoder().encode(meta)
                try metaData.write(to: targetMeta, options: .atomic)

                DispatchQueue.main.async {
                    completion(.success(targetWWW))
                }
            } catch {
                try? self.fileManager.removeItem(at: staging)
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func readLocalMeta(appSlug: String, namespaced: Bool) -> LocalMeta? {
        guard let data = try? Data(contentsOf: metaFileURL(for: appSlug, namespaced: namespaced)) else { return nil }
        return try? JSONDecoder().decode(LocalMeta.self, from: data)
    }

    private func isLiveBundleValid(meta: LocalMeta, appSlug: String, namespaced: Bool) -> Bool {
        let indexPath = wwwDir(for: appSlug, namespaced: namespaced).appendingPathComponent("index.html").path
        guard fileManager.fileExists(atPath: indexPath) else { return false }
        if !namespaced && Self.compareVersions(bundledAppVersion, meta.version) > 0 {
            return false
        }
        return true
    }

    private func downloadSync(session: URLSession, url: URL) throws -> URL {
        let semaphore = DispatchSemaphore(value: 0)
        var resultURL: URL?
        var resultError: Error?

        let task = session.downloadTask(with: url) { tempURL, response, error in
            defer { semaphore.signal() }
            if let error = error {
                resultError = error
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let tempURL = tempURL else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                resultError = NSError(domain: "CraftOTA", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) downloading \(url.lastPathComponent)"])
                return
            }
            let copied = self.fileManager.temporaryDirectory.appendingPathComponent("ota-\(UUID().uuidString)")
            do {
                try self.fileManager.moveItem(at: tempURL, to: copied)
                resultURL = copied
            } catch {
                resultError = error
            }
        }
        task.resume()
        semaphore.wait()

        if let error = resultError { throw error }
        guard let finalURL = resultURL else {
            throw NSError(domain: "CraftOTA", code: -1, userInfo: [NSLocalizedDescriptionKey: "Empty download result"])
        }
        return finalURL
    }

    private func sha256OfFile(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func compareVersions(_ a: String, _ b: String) -> Int {
        let pa = a.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va - vb }
        }
        return 0
    }
}
