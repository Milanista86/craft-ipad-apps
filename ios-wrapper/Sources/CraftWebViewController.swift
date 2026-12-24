import UIKit
import WebKit
import GameController
import UniformTypeIdentifiers

final class CraftWebViewController: UIViewController, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate, UIDocumentPickerDelegate, UIPencilInteractionDelegate {
    private let customAppSlug: String?
    private let customDisplayName: String?
    private let isAllInOneChild: Bool

    private var webView: WKWebView!
    private var loadingOverlay: UIView!
    private var loadingStatusLabel: UILabel!
    private var preferredPort: UInt16 = 18000
    private var pendingExportDir: URL?
    private var pendingExternalFiles: [URL] = []
    private var isPageLoaded = false
    private var isCheckingUpdate = false
    private var availableManifest: OTABundleManager.RemoteVersionManifest?

    var onDismissed: (() -> Void)?

    init(appSlug: String? = nil, appDisplayName: String? = nil, isAllInOneChild: Bool = false) {
        self.customAppSlug = appSlug
        self.customDisplayName = appDisplayName
        self.isAllInOneChild = isAllInOneChild
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return [.all]
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        cleanupPendingExportDir()
    }

    private var effectiveAppSlug: String {
        if let custom = customAppSlug, !custom.isEmpty {
            return custom
        }
        let bundleId = Bundle.main.bundleIdentifier ?? "com.craftsuite.photocraft"
        let lastComponent = bundleId.split(separator: ".").last.map(String.init) ?? "photocraft"
        let cleaned = lastComponent.lowercased().filter { $0.isLetter || $0.isNumber }
        return cleaned.isEmpty ? "photocraft" : cleaned
    }

    private var effectiveDisplayName: String {
        if let custom = customDisplayName, !custom.isEmpty {
            return custom
        }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "Craft"
    }

    private var activeServer: LocalAssetServer {
        isAllInOneChild ? LocalAssetServer.server(for: effectiveAppSlug) : LocalAssetServer.shared
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.118, alpha: 1.0)
        setupWebView()
        setupLoadingOverlay()
        setupPencilInteraction()
        observeAppAndHardwareEvents()
        startLocalServerAndLoad()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        markAsActiveController()
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    func markAsActiveController() {
        activeServer.onExportedFile = { [weak self] exportDir, fileURL in
            self?.presentExportPicker(exportDir: exportDir, fileURL: fileURL)
        }
    }

    private static func deterministicPort(for bundleId: String) -> UInt16 {
        // Stable 32-bit FNV-1a hash across launches (Swift's String.hashValue is randomly seeded per launch)
        var hash: UInt32 = 2166136261
        for byte in bundleId.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return UInt16(18000 + (hash % 1000))
    }

    // MARK: - Setup UI & Native iPadOS Interactions

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        let contentController = WKUserContentController()
        contentController.add(self, name: "craftSaveFile")
        contentController.add(self, name: "craftCheckUpdate")
        contentController.add(self, name: "craftCanvasReady")
        contentController.add(self, name: "craftInboxConsumed")
        contentController.add(self, name: "craftReturnHome")

        let currentVer = OTABundleManager.shared.activeVersion(for: effectiveAppSlug, namespaced: isAllInOneChild)
        let bridgeSource = Self.injectedDesktopBridgeJS
            .replacingOccurrences(of: "__CRAFT_APP_SLUG__", with: effectiveAppSlug)
            .replacingOccurrences(of: "__CRAFT_APP_VERSION__", with: currentVer)
            .replacingOccurrences(of: "__CRAFT_ALL_IN_ONE__", with: isAllInOneChild ? "true" : "false")

        let bridgeScript = WKUserScript(
            source: bridgeSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(bridgeScript)
        config.userContentController = contentController
        config.websiteDataStore = .default()

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor
        webView.scrollView.backgroundColor = view.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false

        // Present as Desktop macOS Safari so eframe/egui uses full desktop layout & shortcuts
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func setupLoadingOverlay() {
        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = view.backgroundColor

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = UILabel()
        titleLabel.text = effectiveDisplayName
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = .white

        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = UIColor(white: 0.78, alpha: 1.0)
        spinner.startAnimating()

        let currentVer = OTABundleManager.shared.activeVersion(for: effectiveAppSlug, namespaced: isAllInOneChild)
        let statusLabel = UILabel()
        statusLabel.text = "Starting v\(currentVer)…"
        statusLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = UIColor(white: 0.62, alpha: 1.0)

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(statusLabel)
        overlay.addSubview(stack)
        view.addSubview(overlay)

        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor)
        ])

        self.loadingOverlay = overlay
        self.loadingStatusLabel = statusLabel
    }

    private func hideLoadingOverlay() {
        guard loadingOverlay != nil, !loadingOverlay.isHidden else { return }
        UIView.animate(withDuration: 0.22, animations: {
            self.loadingOverlay.alpha = 0
        }, completion: { _ in
            self.loadingOverlay.isHidden = true
        })
    }

    private func setupPencilInteraction() {
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        webView.addInteraction(pencilInteraction)
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        let action = UIPencilInteraction.preferredTapAction
        switch action {
        case .switchEraser:
            evaluateJS("window.__craftPencilAction && window.__craftPencilAction('eraser');")
        case .switchPrevious:
            evaluateJS("window.__craftPencilAction && window.__craftPencilAction('previous');")
        case .showColorPalette:
            evaluateJS("window.__craftPencilAction && window.__craftPencilAction('eyedropper');")
        default:
            break
        }
    }

    private func observeAppAndHardwareEvents() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(syncHardwareInputState), name: .GCKeyboardDidConnect, object: nil)
        nc.addObserver(self, selector: #selector(syncHardwareInputState), name: .GCKeyboardDidDisconnect, object: nil)
        nc.addObserver(self, selector: #selector(syncHardwareInputState), name: .GCMouseDidConnect, object: nil)
        nc.addObserver(self, selector: #selector(syncHardwareInputState), name: .GCMouseDidDisconnect, object: nil)
    }

    @objc private func handleWillEnterForeground() {
        let activePort = activeServer.port != 0 ? activeServer.port : preferredPort
        activeServer.restartIfNeeded(preferredPort: activePort)
        syncHardwareInputState()
    }

    @objc private func syncHardwareInputState() {
        let hasKeyboard = GCKeyboard.coalesced != nil
        let hasMouse = !GCMouse.mice().isEmpty
        evaluateJS("window.__craftSetHardwareInput && window.__craftSetHardwareInput(\(hasKeyboard ? "true" : "false"), \(hasMouse ? "true" : "false"));")
    }

    // MARK: - Local Server & Initial Load

    private func startLocalServerAndLoad() {
        let activeWWW: URL
        if isAllInOneChild {
            guard let cachedWWW = OTABundleManager.shared.offlineWebRoot(appSlug: effectiveAppSlug) else {
                hideLoadingOverlay()
                showError("\(effectiveDisplayName) offline files are not downloaded yet.")
                return
            }
            activeWWW = cachedWWW
        } else {
            guard let bundledWWW = Bundle.main.url(forResource: "www", withExtension: nil) else {
                hideLoadingOverlay()
                showError("Missing bundled 'www' directory inside the app bundle.")
                return
            }
            activeWWW = OTABundleManager.shared.activeWebRoot(appSlug: effectiveAppSlug, bundledWWW: bundledWWW)
        }

        let portKey = isAllInOneChild ? "com.craftsuite.\(effectiveAppSlug)" : (Bundle.main.bundleIdentifier ?? "com.craftsuite.craft")
        self.preferredPort = Self.deterministicPort(for: portKey)

        markAsActiveController()
        activeServer.startIfNeeded(rootDirectory: activeWWW, preferredPort: self.preferredPort) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let port):
                if let url = URL(string: "http://127.0.0.1:\(port)/index.html") {
                    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    self.webView.load(request)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                    self?.hideLoadingOverlay()
                }
                if OTABundleManager.shared.shouldRunBackgroundCheck(for: self.effectiveAppSlug) {
                    self.checkForOTAUpdate(userInitiated: false)
                }
            case .failure(let error):
                self.hideLoadingOverlay()
                self.showError("Failed to start local Wasm server: \(error.localizedDescription)")
            }
        }
    }

    private func returnToStudioLauncher() {
        webView?.stopLoading()
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        dismiss(animated: true) { [weak self] in
            self?.onDismissed?()
        }
    }

    // MARK: - Zero-PC Over-The-Air (OTA) Offline Updater

    private func checkForOTAUpdate(userInitiated: Bool) {
        if isCheckingUpdate { return }
        isCheckingUpdate = true
        if userInitiated {
            evaluateJS("window.__craftShowToast && window.__craftShowToast('Checking for updates…');")
        }

        let slug = effectiveAppSlug
        let namespaced = isAllInOneChild
        OTABundleManager.shared.checkForUpdate(appSlug: slug, namespaced: namespaced) { [weak self] result in
            guard let self = self else { return }
            self.isCheckingUpdate = false
            OTABundleManager.shared.markBackgroundCheckDone(for: slug)

            switch result {
            case .upToDate(let currentVersion):
                self.availableManifest = nil
                self.evaluateJS("window.__craftSetUpdateBadge && window.__craftSetUpdateBadge(false);")
                if userInitiated {
                    self.evaluateJS("window.__craftShowToast && window.__craftShowToast('✓ Up to date (v\(currentVersion))');")
                }
            case .updateAvailable(let currentVersion, let manifest):
                self.availableManifest = manifest
                self.evaluateJS("window.__craftSetUpdateBadge && window.__craftSetUpdateBadge(true);")
                if userInitiated {
                    self.promptAndInstallOTA(currentVersion: currentVersion, manifest: manifest)
                } else {
                    self.evaluateJS("window.__craftShowToast && window.__craftShowToast('Update v\(manifest.version) available in ⚙️');")
                }
            case .failed(let message):
                if userInitiated {
                    let cur = OTABundleManager.shared.activeVersion(for: slug, namespaced: namespaced)
                    self.evaluateJS("window.__craftShowToast && window.__craftShowToast('Offline — using cached v\(cur)');")
                    print("OTA check failed: \(message)")
                }
            }
        }
    }

    private func promptAndInstallOTA(currentVersion: String, manifest: OTABundleManager.RemoteVersionManifest) {
        let totalMB = Double(manifest.files.reduce(Int64(0)) { $0 + $1.size }) / (1024.0 * 1024.0)
        let sizeText = String(format: "%.1f MB", totalMB)
        let alert = UIAlertController(
            title: "Update Available",
            message: "\(effectiveDisplayName) v\(manifest.version) is ready (currently v\(currentVersion), \(sizeText)). Update offline bundle now without needing a PC?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Later", style: .cancel))
        alert.addAction(UIAlertAction(title: "Update Now", style: .default) { [weak self] _ in
            self?.performOTAInstall(manifest: manifest)
        })
        present(alert, animated: true)
    }

    private func performOTAInstall(manifest: OTABundleManager.RemoteVersionManifest) {
        loadingOverlay.isHidden = false
        loadingOverlay.alpha = 1
        loadingStatusLabel.text = "Downloading v\(manifest.version)…"

        OTABundleManager.shared.installUpdate(
            appSlug: effectiveAppSlug,
            namespaced: isAllInOneChild,
            manifest: manifest,
            progress: { [weak self] current, total, _ in
                self?.loadingStatusLabel.text = "Updating v\(manifest.version) (\(current)/\(total))…"
            },
            completion: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let newWWWRoot):
                    self.availableManifest = nil
                    self.evaluateJS("window.__craftSetUpdateBadge && window.__craftSetUpdateBadge(false);")
                    self.activeServer.setRootDirectory(newWWWRoot)
                    self.loadingStatusLabel.text = "Starting v\(manifest.version)…"
                    let port = self.activeServer.port != 0 ? self.activeServer.port : self.preferredPort
                    if let url = URL(string: "http://127.0.0.1:\(port)/index.html") {
                        self.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                        self?.hideLoadingOverlay()
                    }
                case .failure(let error):
                    self.hideLoadingOverlay()
                    self.showError("Update failed (your current version is safe): \(error.localizedDescription)")
                }
            }
        )
    }

    // MARK: - Files App "Open In..." Support

    func openExternalFile(at url: URL) {
        if !isPageLoaded {
            pendingExternalFiles.append(url)
            return
        }
        deliverExternalFileToWebView(url)
    }

    private func deliverExternalFileToWebView(_ url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess { url.stopAccessingSecurityScopedResource() }
        }

        let filename = url.lastPathComponent.isEmpty ? "document" : url.lastPathComponent
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)-\(filename)")
        do {
            try FileManager.default.copyItem(at: url, to: tempCopy)
            let inboxId = activeServer.registerInboxFile(url: tempCopy, filename: filename)
            let escapedName = filename
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            evaluateJS("window.__craftOpenInboxFile && window.__craftOpenInboxFile('\(inboxId)', '\(escapedName)');")
        } catch {
            showError("Could not open file '\(filename)': \(error.localizedDescription)")
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isPageLoaded = true
        syncHardwareInputState()
        if availableManifest != nil {
            evaluateJS("window.__craftSetUpdateBadge && window.__craftSetUpdateBadge(true);")
        }
        if !pendingExternalFiles.isEmpty {
            let queued = pendingExternalFiles
            pendingExternalFiles.removeAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                for fileURL in queued {
                    self?.deliverExternalFileToWebView(fileURL)
                }
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let portToRestore = activeServer.port != 0 ? activeServer.port : preferredPort
        activeServer.restartIfNeeded(preferredPort: portToRestore) { [weak self] _ in
            guard let self = self else { return }
            if let currentURL = self.webView.url {
                self.webView.load(URLRequest(url: currentURL, cachePolicy: .reloadIgnoringLocalCacheData))
            } else if let fallbackURL = URL(string: "http://127.0.0.1:\(portToRestore)/index.html") {
                self.webView.load(URLRequest(url: fallbackURL, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        }
    }

    // MARK: - Native File Export Bridge (Streaming + Base64 Fallback)

    private func cleanupPendingExportDir() {
        if let dir = pendingExportDir {
            try? FileManager.default.removeItem(at: dir)
            pendingExportDir = nil
        }
    }

    private func presentExportPicker(exportDir: URL, fileURL: URL) {
        cleanupPendingExportDir()
        self.pendingExportDir = exportDir
        let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        present(picker, animated: true)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "craftCanvasReady":
            hideLoadingOverlay()
        case "craftReturnHome":
            if isAllInOneChild {
                returnToStudioLauncher()
            }
        case "craftCheckUpdate":
            if let manifest = availableManifest {
                let cur = OTABundleManager.shared.activeVersion(for: effectiveAppSlug, namespaced: isAllInOneChild)
                promptAndInstallOTA(currentVersion: cur, manifest: manifest)
            } else {
                checkForOTAUpdate(userInitiated: true)
            }
        case "craftInboxConsumed":
            if let id = message.body as? String {
                activeServer.removeInboxFile(id: id)
            }
        case "craftSaveFile":
            guard let body = message.body as? [String: Any],
                  let filename = body["filename"] as? String,
                  let base64 = body["base64"] as? String,
                  let fileData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
                return
            }
            let safeName = filename.isEmpty ? "Untitled" : (filename as NSString).lastPathComponent
            let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("craft-export-\(UUID().uuidString)", isDirectory: true)
            let tempURL = exportDir.appendingPathComponent(safeName)
            do {
                try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
                try fileData.write(to: tempURL, options: .atomic)
                presentExportPicker(exportDir: exportDir, fileURL: tempURL)
            } catch {
                try? FileManager.default.removeItem(at: exportDir)
                showError("Could not save file: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        cleanupPendingExportDir()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        cleanupPendingExportDir()
    }

    // MARK: - WKUIDelegate (Native JS Alerts / Confirmations / Prompts)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = defaultText
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    private func evaluateJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func showError(_ text: String) {
        DispatchQueue.main.async {
            let alert = UIAlertController(title: self.effectiveDisplayName, message: text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            self.present(alert, animated: true)
        }
    }

    // MARK: - Injected iPadOS Desktop Bridge

    private static let injectedDesktopBridgeJS = #"""
    (function() {
        if (window.__craftNativeBridgeInstalled) return;
        window.__craftNativeBridgeInstalled = true;
        const CRAFT_APP_SLUG = "__CRAFT_APP_SLUG__";
        const CRAFT_APP_VERSION = "__CRAFT_APP_VERSION__";
        const CRAFT_ALL_IN_ONE = __CRAFT_ALL_IN_ONE__;

        function sendBlobBase64Fallback(blob, filename) {
            const reader = new FileReader();
            reader.onloadend = function() {
                const dataUrl = reader.result || "";
                const commaIndex = dataUrl.indexOf(",");
                const base64 = commaIndex >= 0 ? dataUrl.substring(commaIndex + 1) : dataUrl;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftSaveFile) {
                    window.webkit.messageHandlers.craftSaveFile.postMessage({
                        filename: filename || "download",
                        base64: base64
                    });
                }
            };
            reader.readAsDataURL(blob);
        }

        function sendBlobToNativeFiles(blob, filename) {
            const safeName = filename || "download";
            if (window.location.hostname === "127.0.0.1") {
                fetch("/__craft_export?name=" + encodeURIComponent(safeName), {
                    method: "POST",
                    body: blob
                }).then(function(r) {
                    if (!r.ok) throw new Error("HTTP " + r.status);
                }).catch(function() {
                    sendBlobBase64Fallback(blob, safeName);
                });
                return;
            }
            sendBlobBase64Fallback(blob, safeName);
        }

        const originalClick = HTMLAnchorElement.prototype.click;
        HTMLAnchorElement.prototype.click = function() {
            const hasDownload = this.hasAttribute("download") || Boolean(this.download);
            const href = this.href || "";
            if (hasDownload && (href.startsWith("blob:") || href.startsWith("data:"))) {
                const fname = this.getAttribute("download") || this.download || "document";
                fetch(href)
                    .then(r => r.blob())
                    .then(blob => sendBlobToNativeFiles(blob, fname))
                    .catch(() => originalClick.apply(this, arguments));
                return;
            }
            return originalClick.apply(this, arguments);
        };

        if (!window.showSaveFilePicker) {
            window.showSaveFilePicker = async function(options) {
                const suggestedName = (options && options.suggestedName) ? options.suggestedName : "document";
                return {
                    name: suggestedName,
                    createWritable: async function() {
                        const chunks = [];
                        return {
                            write: async function(data) {
                                if (data && data.data) {
                                    chunks.push(data.data);
                                } else {
                                    chunks.push(data);
                                }
                            },
                            close: async function() {
                                const blob = new Blob(chunks);
                                sendBlobToNativeFiles(blob, suggestedName);
                            }
                        };
                    }
                };
            };
        }

        let signaledReady = false;
        function notifyCanvasReady() {
            if (signaledReady) return;
            signaledReady = true;
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftCanvasReady) {
                window.webkit.messageHandlers.craftCanvasReady.postMessage({});
            }
        }
        window.addEventListener("TrunkApplicationStarted", function() {
            setTimeout(notifyCanvasReady, 180);
        });

        window.addEventListener("DOMContentLoaded", function() {
            let meta = document.querySelector('meta[name="viewport"]');
            if (!meta) {
                meta = document.createElement("meta");
                meta.name = "viewport";
                document.head.appendChild(meta);
            }
            meta.content = "width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no, viewport-fit=cover";

            const style = document.createElement("style");
            style.textContent = `
                html, body, canvas {
                    overscroll-behavior: none !important;
                    -webkit-touch-callout: none !important;
                    -webkit-user-select: none !important;
                    user-select: none !important;
                    touch-action: none !important;
                }
                #craft-ipad-helper {
                    position: fixed;
                    right: 12px;
                    bottom: 12px;
                    z-index: 2147483647;
                    display: flex;
                    align-items: center;
                    gap: 6px;
                    background: rgba(24, 24, 28, 0.84);
                    backdrop-filter: blur(12px);
                    -webkit-backdrop-filter: blur(12px);
                    border: 1px solid rgba(255, 255, 255, 0.16);
                    border-radius: 999px;
                    padding: 4px 8px;
                    font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
                    color: #f0f0f5;
                    box-shadow: 0 4px 16px rgba(0,0,0,0.35);
                    touch-action: none;
                    user-select: none;
                    -webkit-user-select: none;
                    transition: opacity 0.2s ease;
                }
                #craft-ipad-helper.desktop-subtle.collapsed {
                    opacity: 0.24;
                }
                #craft-ipad-helper.desktop-subtle.collapsed:hover {
                    opacity: 0.95;
                }
                #craft-ipad-helper.collapsed .helper-btn {
                    display: none;
                }
                #craft-ipad-helper button {
                    position: relative;
                    appearance: none;
                    border: none;
                    background: rgba(255, 255, 255, 0.1);
                    color: #f0f0f5;
                    padding: 5px 9px;
                    border-radius: 999px;
                    font: inherit;
                    cursor: pointer;
                    white-space: nowrap;
                }
                #craft-ipad-helper button.active {
                    background: #0a84ff;
                    color: #fff;
                }
                #craft-ipad-helper.has-update #craft-toggle-btn::after,
                #craft-ipad-helper.has-update #craft-reload-btn::after {
                    content: "";
                    position: absolute;
                    top: 2px;
                    right: 2px;
                    width: 7px;
                    height: 7px;
                    border-radius: 50%;
                    background: #30d158;
                    box-shadow: 0 0 6px #30d158;
                }
            `;
            document.head.appendChild(style);

            const checkCanvasInterval = setInterval(function() {
                const canvas = document.querySelector("canvas");
                const loading = document.getElementById(CRAFT_APP_SLUG + "_loading") || document.getElementById("loading");
                if (canvas && (!loading || loading.style.display === "none")) {
                    notifyCanvasReady();
                    clearInterval(checkCanvasInterval);
                }
            }, 250);
            setTimeout(function() { clearInterval(checkCanvasInterval); notifyCanvasReady(); }, 4500);

            if (document.getElementById("craft-ipad-helper")) return;

            const toast = document.createElement("div");
            toast.id = "craft-ipad-toast";
            toast.style.cssText = "position:fixed;top:34px;left:50%;transform:translateX(-50%);z-index:2147483647;background:rgba(20,20,24,0.9);color:#fff;border:1px solid rgba(255,255,255,0.16);border-radius:999px;padding:7px 15px;font:600 12px/1 -apple-system,BlinkMacSystemFont,sans-serif;pointer-events:none;opacity:0;transition:opacity 0.15s ease;box-shadow:0 4px 12px rgba(0,0,0,0.35);";
            document.body.appendChild(toast);
            let toastTimer = null;
            function showToast(text) {
                toast.textContent = text;
                toast.style.opacity = "1";
                if (toastTimer) clearTimeout(toastTimer);
                toastTimer = setTimeout(function() { toast.style.opacity = "0"; }, 1400);
            }
            window.__craftShowToast = showToast;

            function sendKeyShortcut(key, code, keyCode, ctrlOrCmd, shift) {
                const opts = {
                    key: key, code: code, keyCode: keyCode, which: keyCode,
                    ctrlKey: Boolean(ctrlOrCmd), metaKey: Boolean(ctrlOrCmd), shiftKey: Boolean(shift),
                    bubbles: true, cancelable: true
                };
                const target = document.querySelector("canvas") || window;
                target.dispatchEvent(new KeyboardEvent("keydown", opts));
                setTimeout(function() {
                    target.dispatchEvent(new KeyboardEvent("keyup", opts));
                }, 20);
            }

            window.__craftPencilAction = function(action) {
                if (action === "eraser") {
                    sendKeyShortcut("e", "KeyE", 69, false, false);
                    showToast("✏️ Eraser");
                } else if (action === "previous") {
                    sendKeyShortcut("b", "KeyB", 66, false, false);
                    showToast("✏️ Brush");
                } else if (action === "eyedropper") {
                    sendKeyShortcut("i", "KeyI", 73, false, false);
                    showToast("🎨 Eyedropper");
                }
            };

            window.__craftOpenInboxFile = async function(inboxId, filename) {
                try {
                    const resp = await fetch("/__craft_inbox/" + encodeURIComponent(inboxId));
                    if (!resp.ok) throw new Error("HTTP " + resp.status);
                    const blob = await resp.blob();
                    const file = new File([blob], filename, { type: blob.type || "application/octet-stream" });
                    const dt = new DataTransfer();
                    dt.items.add(file);
                    const target = document.querySelector("canvas") || document.body;
                    target.dispatchEvent(new DragEvent("dragenter", { bubbles: true, cancelable: true, dataTransfer: dt }));
                    target.dispatchEvent(new DragEvent("dragover", { bubbles: true, cancelable: true, dataTransfer: dt }));
                    target.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt }));
                    showToast("📂 Opened " + filename);
                } catch (err) {
                    showToast("Could not open " + filename);
                } finally {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftInboxConsumed) {
                        window.webkit.messageHandlers.craftInboxConsumed.postMessage(inboxId);
                    }
                }
            };

            let isRightClickArmed = false;
            const bar = document.createElement("div");
            bar.id = "craft-ipad-helper";
            bar.className = "collapsed";
            const homeBtnHtml = CRAFT_ALL_IN_ONE
                ? '<button id="craft-home-btn" class="helper-btn" title="Switch App (ArtCraft Studio)">🏠 Apps</button>'
                : '';
            bar.innerHTML = `
                ${homeBtnHtml}
                <button id="craft-undo-btn" class="helper-btn" title="Undo (Cmd+Z)">↩️</button>
                <button id="craft-redo-btn" class="helper-btn" title="Redo (Cmd+Y)">↪️</button>
                <button id="craft-del-btn" class="helper-btn" title="Delete Selected">⌫</button>
                <button id="craft-rc-btn" class="helper-btn" title="Tap then touch canvas to Right-Click">Right-Click</button>
                <button id="craft-kb-btn" class="helper-btn" title="Toggle iPad On-Screen Keyboard">⌨️</button>
                <button id="craft-reload-btn" class="helper-btn" title="Check for Offline OTA Update (v${CRAFT_APP_VERSION})">🔄</button>
                <button id="craft-toggle-btn" title="Tap to open tools, or drag to move">⚙️</button>
            `;
            document.body.appendChild(bar);

            window.__craftSetHardwareInput = function(hasKeyboard, hasMouse) {
                bar.classList.toggle("desktop-subtle", Boolean(hasKeyboard || hasMouse));
            };
            window.__craftSetUpdateBadge = function(hasUpdate) {
                bar.classList.toggle("has-update", Boolean(hasUpdate));
            };

            function clampBarToViewport() {
                if (bar.style.left && bar.style.left !== "auto") {
                    const rect = bar.getBoundingClientRect();
                    const maxLeft = Math.max(6, window.innerWidth - rect.width - 6);
                    const maxTop = Math.max(6, window.innerHeight - rect.height - 6);
                    bar.style.left = Math.min(Math.max(6, parseFloat(bar.style.left) || 6), maxLeft) + "px";
                    bar.style.top = Math.min(Math.max(6, parseFloat(bar.style.top) || 6), maxTop) + "px";
                }
            }
            try {
                const savedPos = JSON.parse(localStorage.getItem("craft_helper_pos") || "null");
                if (savedPos && typeof savedPos.left === "number" && typeof savedPos.top === "number") {
                    bar.style.left = savedPos.left + "px";
                    bar.style.top = savedPos.top + "px";
                    bar.style.right = "auto";
                    bar.style.bottom = "auto";
                    clampBarToViewport();
                }
            } catch (e) {}
            window.addEventListener("resize", clampBarToViewport);
            window.addEventListener("orientationchange", function() {
                setTimeout(clampBarToViewport, 120);
            });

            const homeBtn = document.getElementById("craft-home-btn");
            const undoBtn = document.getElementById("craft-undo-btn");
            const redoBtn = document.getElementById("craft-redo-btn");
            const delBtn = document.getElementById("craft-del-btn");
            const rcBtn = document.getElementById("craft-rc-btn");
            const kbBtn = document.getElementById("craft-kb-btn");
            const reloadBtn = document.getElementById("craft-reload-btn");
            const toggleBtn = document.getElementById("craft-toggle-btn");

            let dragStart = null;
            let didDragPill = false;
            toggleBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                toggleBtn.setPointerCapture(e.pointerId);
                const rect = bar.getBoundingClientRect();
                dragStart = { x: e.clientX, y: e.clientY, left: rect.left, top: rect.top };
                didDragPill = false;
            });
            toggleBtn.addEventListener("pointermove", function(e) {
                if (!dragStart) return;
                const dx = e.clientX - dragStart.x;
                const dy = e.clientY - dragStart.y;
                if (Math.hypot(dx, dy) > 6) {
                    didDragPill = true;
                    const rect = bar.getBoundingClientRect();
                    bar.style.left = Math.min(Math.max(6, dragStart.left + dx), window.innerWidth - rect.width - 6) + "px";
                    bar.style.top = Math.min(Math.max(6, dragStart.top + dy), window.innerHeight - rect.height - 6) + "px";
                    bar.style.right = "auto";
                    bar.style.bottom = "auto";
                }
            });
            toggleBtn.addEventListener("pointerup", function(e) {
                if (!dragStart) return;
                e.stopPropagation();
                if (didDragPill) {
                    try {
                        const rect = bar.getBoundingClientRect();
                        localStorage.setItem("craft_helper_pos", JSON.stringify({ left: rect.left, top: rect.top }));
                    } catch (err) {}
                } else {
                    bar.classList.toggle("collapsed");
                    clampBarToViewport();
                }
                dragStart = null;
                didDragPill = false;
            });

            if (homeBtn) {
                homeBtn.addEventListener("pointerdown", function(e) {
                    e.stopPropagation();
                    e.preventDefault();
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftReturnHome) {
                        window.webkit.messageHandlers.craftReturnHome.postMessage({});
                    }
                });
            }
            undoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                sendKeyShortcut("z", "KeyZ", 90, true, false);
                showToast("↩️ Undo");
            });
            redoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                sendKeyShortcut("y", "KeyY", 89, true, false);
                showToast("↪️ Redo");
            });
            delBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                sendKeyShortcut("Delete", "Delete", 46, false, false);
                sendKeyShortcut("Backspace", "Backspace", 8, false, false);
            });
            rcBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                isRightClickArmed = !isRightClickArmed;
                rcBtn.classList.toggle("active", isRightClickArmed);
                if (isRightClickArmed) showToast("Tap canvas to Right-Click");
            });

            kbBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                let input = document.querySelector("input, textarea");
                if (!input) {
                    input = document.createElement("input");
                    input.type = "text";
                    input.style.cssText = "position:fixed;opacity:0;pointer-events:none;left:0;top:0;width:1px;height:1px;";
                    document.body.appendChild(input);
                }
                input.focus();
            });

            reloadBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftCheckUpdate) {
                    window.webkit.messageHandlers.craftCheckUpdate.postMessage({});
                } else {
                    window.location.reload();
                }
            });

            window.addEventListener("pointerdown", function(e) {
                if (!isRightClickArmed) return;
                if (bar.contains(e.target)) return;
                isRightClickArmed = false;
                rcBtn.classList.remove("active");
                e.stopImmediatePropagation();
                e.preventDefault();

                const target = e.target;
                const opts = {
                    bubbles: true,
                    cancelable: true,
                    clientX: e.clientX,
                    clientY: e.clientY,
                    screenX: e.screenX,
                    screenY: e.screenY,
                    button: 2,
                    buttons: 2
                };
                target.dispatchEvent(new PointerEvent("pointerdown", opts));
                target.dispatchEvent(new MouseEvent("mousedown", opts));
                target.dispatchEvent(new MouseEvent("contextmenu", opts));
                target.dispatchEvent(new PointerEvent("pointerup", { ...opts, buttons: 0 }));
                target.dispatchEvent(new MouseEvent("mouseup", { ...opts, buttons: 0 }));
            }, true);

            let touchState = null;
            window.addEventListener("touchstart", function(e) {
                if (bar.contains(e.target)) return;
                const count = e.touches.length;
                if (count >= 2) {
                    const pts = [];
                    for (let i = 0; i < count; i++) pts.push({ x: e.touches[i].clientX, y: e.touches[i].clientY });
                    const dist = count === 2 ? Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y) : 0;
                    touchState = {
                        maxFingers: Math.max(touchState ? touchState.maxFingers : 0, count),
                        startTime: touchState ? touchState.startTime : Date.now(),
                        startPts: pts,
                        lastDist: dist,
                        maxMove: touchState ? touchState.maxMove : 0
                    };
                }
            }, { passive: true });

            window.addEventListener("touchmove", function(e) {
                if (!touchState) return;
                const count = e.touches.length;
                if (count >= 2 && touchState.startPts.length >= 2) {
                    const dx0 = e.touches[0].clientX - touchState.startPts[0].x;
                    const dy0 = e.touches[0].clientY - touchState.startPts[0].y;
                    touchState.maxMove = Math.max(touchState.maxMove, Math.hypot(dx0, dy0));
                    if (count === 2) {
                        const x0 = e.touches[0].clientX, y0 = e.touches[0].clientY;
                        const x1 = e.touches[1].clientX, y1 = e.touches[1].clientY;
                        const newDist = Math.hypot(x1 - x0, y1 - y0);
                        const deltaDist = touchState.lastDist - newDist;
                        if (Math.abs(deltaDist) > 3 && touchState.maxMove > 12) {
                            const canvas = document.querySelector("canvas");
                            if (canvas) {
                                canvas.dispatchEvent(new WheelEvent("wheel", {
                                    deltaY: deltaDist * 1.4,
                                    ctrlKey: true,
                                    metaKey: true,
                                    clientX: (x0 + x1) / 2,
                                    clientY: (y0 + y1) / 2,
                                    bubbles: true,
                                    cancelable: true
                                }));
                            }
                            touchState.lastDist = newDist;
                        }
                    }
                }
            }, { passive: true });

            window.addEventListener("touchend", function(e) {
                if (!touchState) return;
                if (e.touches.length === 0) {
                    const elapsed = Date.now() - touchState.startTime;
                    if (elapsed < 260 && touchState.maxMove < 14) {
                        if (touchState.maxFingers === 2) {
                            sendKeyShortcut("z", "KeyZ", 90, true, false);
                            showToast("↩️ Undo");
                        } else if (touchState.maxFingers === 3) {
                            sendKeyShortcut("y", "KeyY", 89, true, false);
                            showToast("↪️ Redo");
                        }
                    }
                    touchState = null;
                }
            }, { passive: true });

            window.addEventListener("touchcancel", function() { touchState = null; }, { passive: true });
        });
    })();
    """#
}
