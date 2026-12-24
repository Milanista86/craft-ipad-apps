import Foundation
import CryptoKit

/// Manages zero-PC Over-The-Air (OTA) offline web bundle updates for each Craft iPadOS app.
/// Downloads verified releases from GitHub Pages into Application Support/CraftLiveBundle/www,
/// verifies every file's SHA-256 hash before atomically swapping, and automatically falls back
/// to the bundled www/ inside the .ipa if anything fails or if a newer .ipa is sideloaded.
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
    private let lastCheckDefaultsKey = "com.craftsuite.ota.lastCheckTimestamp"
    private let fileManager = FileManager.default
    private let workQueue = DispatchQueue(label: "com.craftsuite.ota.manager", qos: .utility)

    private var liveContainerDir: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("CraftLiveBundle", isDirectory: true)
    }

    private var liveWWWDir: URL {
        liveContainerDir.appendingPathComponent("www", isDirectory: true)
    }

    private var stagingDir: URL {
        liveContainerDir.appendingPathComponent("staging", isDirectory: true)
    }

    private var metaFileURL: URL {
        liveContainerDir.appendingPathComponent("meta.json")
    }

    var bundledAppVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CraftUpstreamVersion") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
    }

    var activeVersion: String {
        if let meta = readLocalMeta(), isLiveBundleValid(meta: meta) {
            return meta.version
        }
        return bundledAppVersion
    }

    var activeBuildId: String? {
        if let meta = readLocalMeta(), isLiveBundleValid(meta: meta) {
            return meta.buildId
        }
        return nil
    }

    /// Returns the active web root directory: either the verified OTA bundle in Application Support
    /// or the immutable bundled `www` folder inside the .ipa.
    func activeWebRoot(bundledWWW: URL) -> URL {
        if let meta = readLocalMeta() {
            if isLiveBundleValid(meta: meta) {
                return liveWWWDir
            } else {
                // Bundled .ipa is newer than (or invalidated) the cached OTA bundle — clear stale cache
                try? fileManager.removeItem(at: liveWWWDir)
                try? fileManager.removeItem(at: metaFileURL)
            }
        }
        return bundledWWW
    }

    func shouldRunBackgroundCheck() -> Bool {
        let last = UserDefaults.standard.double(forKey: lastCheckDefaultsKey)
        let now = Date().timeIntervalSince1970
        // Throttle automatic background checks to once every 12 hours
        return (now - last) > (12 * 3600)
    }

    func markBackgroundCheckDone() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckDefaultsKey)
    }

    func checkForUpdate(appSlug: String, completion: @escaping (UpdateCheckResult) -> Void) {
        let urlString = "\(basePagesURL)/\(appSlug)/version.json?t=\(Int(Date().timeIntervalSince1970))"
        guard let url = URL(string: urlString) else {
            DispatchQueue.main.async { completion(.failed("Invalid update URL")) }
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)

        session.dataTask(with: url) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async { completion(.failed(error.localizedDescription)) }
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async { completion(.failed("Update server returned HTTP \(code)")) }
                return
            }
            do {
                let manifest = try JSONDecoder().decode(RemoteVersionManifest.self, from: data)
                let currentVer = self.activeVersion
                let currentBuild = self.activeBuildId
                let cmp = Self.compareVersions(manifest.version, currentVer)
                let isNewer = (cmp > 0) || (cmp == 0 && currentBuild != nil && manifest.buildId != currentBuild)
                DispatchQueue.main.async {
                    if isNewer {
                        completion(.updateAvailable(currentVersion: currentVer, manifest: manifest))
                    } else {
                        completion(.upToDate(currentVersion: currentVer))
                    }
                }
            } catch {
                DispatchQueue.main.async { completion(.failed("Could not parse update manifest")) }
            }
        }.resume()
    }

    /// Downloads every file in `manifest` into a staging folder, verifies every file's SHA-256,
    /// and atomically activates the new offline bundle.
    func installUpdate(
        appSlug: String,
        manifest: RemoteVersionManifest,
        progress: @escaping (Int, Int, String) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.fileManager.createDirectory(at: self.liveContainerDir, withIntermediateDirectories: true)
                try? self.fileManager.removeItem(at: self.stagingDir)
                try self.fileManager.createDirectory(at: self.stagingDir, withIntermediateDirectories: true)

                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 600
                let session = URLSession(configuration: config)

                let total = manifest.files.count
                for (index, entry) in manifest.files.enumerated() {
                    // Reject any suspicious path traversal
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

                    let destURL = self.stagingDir.appendingPathComponent(cleanRel)
                    try self.fileManager.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try self.fileManager.moveItem(at: downloadedTempURL, to: destURL)
                }

                // Verify index.html exists in staging before swapping
                let stagedIndex = self.stagingDir.appendingPathComponent("index.html")
                guard self.fileManager.fileExists(atPath: stagedIndex.path) else {
                    throw NSError(domain: "CraftOTA", code: 13, userInfo: [NSLocalizedDescriptionKey: "Downloaded bundle missing index.html"])
                }

                // Atomic swap: replace liveWWWDir with stagingDir
                if self.fileManager.fileExists(atPath: self.liveWWWDir.path) {
                    _ = try self.fileManager.replaceItemAt(self.liveWWWDir, withItemAt: self.stagingDir)
                } else {
                    try self.fileManager.moveItem(at: self.stagingDir, to: self.liveWWWDir)
                }

                let meta = LocalMeta(
                    version: manifest.version,
                    buildId: manifest.buildId,
                    bundledAppVersion: self.bundledAppVersion
                )
                let metaData = try JSONEncoder().encode(meta)
                try metaData.write(to: self.metaFileURL, options: .atomic)

                DispatchQueue.main.async {
                    completion(.success(self.liveWWWDir))
                }
            } catch {
                try? self.fileManager.removeItem(at: self.stagingDir)
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func readLocalMeta() -> LocalMeta? {
        guard let data = try? Data(contentsOf: metaFileURL) else { return nil }
        return try? JSONDecoder().decode(LocalMeta.self, from: data)
    }

    private func isLiveBundleValid(meta: LocalMeta) -> Bool {
        let indexPath = liveWWWDir.appendingPathComponent("index.html").path
        guard fileManager.fileExists(atPath: indexPath) else { return false }
        // If user installed a newer .ipa than the OTA version, prefer the fresh .ipa bundle
        if Self.compareVersions(bundledAppVersion, meta.version) > 0 {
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

    /// Semver-style numeric comparison: returns >0 if a > b, <0 if a < b, 0 if equal.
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
