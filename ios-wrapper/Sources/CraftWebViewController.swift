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
        contentController.add(self, name: "craftHaptic")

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
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.impactOccurred()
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
        case "craftHaptic":
            let style = (message.body as? String) ?? "light"
            if style == "selection" {
                let gen = UISelectionFeedbackGenerator()
                gen.selectionChanged()
            } else if style == "medium" {
                let gen = UIImpactFeedbackGenerator(style: .medium)
                gen.impactOccurred()
            } else {
                let gen = UIImpactFeedbackGenerator(style: .light)
                gen.impactOccurred()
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
                    flex-wrap: nowrap;
                    width: max-content;
                    max-width: calc(100vw - 16px);
                    overflow-x: auto;
                    scrollbar-width: none;
                    gap: 6px;
                    background: rgba(24, 24, 28, 0.88);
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
                #craft-ipad-helper::-webkit-scrollbar {
                    display: none;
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
                #craft-mod-pad {
                    position: fixed;
                    left: 14px;
                    bottom: 64px;
                    max-width: calc(100vw - 16px);
                    z-index: 2147483646;
                    display: none;
                    flex-direction: column;
                    gap: 6px;
                    background: rgba(20, 22, 27, 0.92);
                    backdrop-filter: blur(14px);
                    -webkit-backdrop-filter: blur(14px);
                    border: 1px solid rgba(255, 255, 255, 0.16);
                    border-radius: 16px;
                    padding: 8px;
                    font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
                    color: #f3f4f6;
                    box-shadow: 0 10px 28px rgba(0, 0, 0, 0.45);
                    touch-action: none;
                    user-select: none;
                    -webkit-user-select: none;
                }
                #craft-kb-bar {
                    position: fixed;
                    top: 14px;
                    left: 50%;
                    transform: translateX(-50%);
                    z-index: 2147483647;
                    display: none;
                    align-items: center;
                    gap: 6px;
                    max-width: calc(100vw - 20px);
                    background: rgba(20, 22, 27, 0.94);
                    backdrop-filter: blur(14px);
                    -webkit-backdrop-filter: blur(14px);
                    border: 1px solid rgba(45, 129, 255, 0.45);
                    border-radius: 14px;
                    padding: 6px 8px;
                    box-shadow: 0 12px 32px rgba(0, 0, 0, 0.55);
                    font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                }
                #craft-kb-bar.open {
                    display: flex;
                }
                #craft-kb-input {
                    width: min(240px, 42vw);
                    height: 34px;
                    padding: 0 10px;
                    border-radius: 9px;
                    border: 1px solid rgba(255, 255, 255, 0.18);
                    background: rgba(255, 255, 255, 0.08);
                    color: #ffffff;
                    font-size: 16px !important;
                    outline: none;
                    -webkit-user-select: text !important;
                    user-select: text !important;
                    touch-action: manipulation !important;
                }
                #craft-kb-input:focus {
                    border-color: #2d81ff;
                }
                #craft-kb-bar button {
                    appearance: none;
                    border: 1px solid rgba(255, 255, 255, 0.14);
                    background: rgba(255, 255, 255, 0.1);
                    color: #f3f4f6;
                    height: 34px;
                    padding: 0 9px;
                    border-radius: 9px;
                    font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
                    cursor: pointer;
                    white-space: nowrap;
                }
                #craft-kb-bar button.kb-done {
                    background: #2d81ff;
                    border-color: #2d81ff;
                    color: #ffffff;
                }
                #craft-mod-pad.open {
                    display: flex;
                }
                #craft-mod-pad .mod-row {
                    display: flex;
                    align-items: center;
                    gap: 5px;
                    flex-wrap: nowrap;
                }
                #craft-mod-pad .mod-drag {
                    font-size: 11px;
                    color: rgba(255, 255, 255, 0.48);
                    padding: 4px 6px;
                    cursor: grab;
                }
                #craft-mod-pad button {
                    appearance: none;
                    border: 1px solid rgba(255, 255, 255, 0.12);
                    background: rgba(255, 255, 255, 0.08);
                    color: #f3f4f6;
                    padding: 7px 10px;
                    border-radius: 10px;
                    font: inherit;
                    cursor: pointer;
                    white-space: nowrap;
                    transition: background 0.12s ease, border-color 0.12s ease;
                }
                #craft-mod-pad button:active {
                    background: rgba(255, 255, 255, 0.2);
                }
                #craft-mod-pad button.active {
                    background: #0a84ff;
                    border-color: #3b9cff;
                    color: #ffffff;
                    box-shadow: 0 0 10px rgba(10, 132, 255, 0.45);
                }
                #craft-mod-pad button.quick-btn {
                    padding: 6px 8px;
                    font-size: 11px;
                    color: #d1d5db;
                }
                #craft-rc-ring {
                    position: fixed;
                    width: 44px;
                    height: 44px;
                    margin-left: -22px;
                    margin-top: -22px;
                    border-radius: 50%;
                    border: 2px solid rgba(45, 129, 255, 0.9);
                    background: rgba(45, 129, 255, 0.16);
                    pointer-events: none;
                    z-index: 2147483647;
                    opacity: 0;
                    transform: scale(0.5);
                    transition: transform 0.18s ease, opacity 0.18s ease;
                }
                #craft-rc-ring.pop {
                    opacity: 1;
                    transform: scale(1.15);
                }
                #craft-help-modal {
                    position: fixed;
                    inset: 0;
                    z-index: 2147483647;
                    display: none;
                    align-items: center;
                    justify-content: center;
                    padding: 20px;
                    background: rgba(8, 10, 14, 0.74);
                    backdrop-filter: blur(10px);
                    -webkit-backdrop-filter: blur(10px);
                    font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                    color: #f3f4f6;
                }
                #craft-help-modal.open {
                    display: flex;
                }
                #craft-help-card {
                    width: min(460px, 94vw);
                    background: #14161b;
                    border: 1px solid rgba(255, 255, 255, 0.14);
                    border-radius: 18px;
                    padding: 20px 22px;
                    box-shadow: 0 20px 48px rgba(0, 0, 0, 0.55);
                }
                #craft-help-card h3 {
                    margin: 0 0 12px 0;
                    font-size: 17px;
                    font-weight: 700;
                    display: flex;
                    align-items: center;
                    justify-content: space-between;
                }
                #craft-help-card ul {
                    list-style: none;
                    margin: 0;
                    padding: 0;
                    display: flex;
                    flex-direction: column;
                    gap: 9px;
                    font-size: 13px;
                    line-height: 1.45;
                    color: #b4bac6;
                }
                #craft-help-card li strong {
                    color: #ffffff;
                }
                #craft-help-close {
                    margin-top: 16px;
                    width: 100%;
                    padding: 10px;
                    border: none;
                    border-radius: 10px;
                    background: #2d81ff;
                    color: #ffffff;
                    font: 600 13.5px -apple-system, BlinkMacSystemFont, sans-serif;
                    cursor: pointer;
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

            function triggerHaptic(style) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftHaptic) {
                        window.webkit.messageHandlers.craftHaptic.postMessage(style || "light");
                    }
                } catch (e) {}
            }

            let isRightClickArmed = false;
            const bar = document.createElement("div");
            bar.id = "craft-ipad-helper";
            bar.className = "collapsed";
            const homeBtnHtml = CRAFT_ALL_IN_ONE
                ? '<button id="craft-home-btn" class="helper-btn" title="Switch App (ArtCraft Studio)">🏠 Apps</button>'
                : '';
            bar.innerHTML = `
                ${homeBtnHtml}
                <button id="craft-mod-btn" class="helper-btn" title="Toggle Pro Modifier & Shortcut Pad (Shift / Ctrl / Alt / Space)">⌘ Pad</button>
                <button id="craft-undo-btn" class="helper-btn" title="Undo (Cmd+Z)">↩️</button>
                <button id="craft-redo-btn" class="helper-btn" title="Redo (Cmd+Y)">↪️</button>
                <button id="craft-del-btn" class="helper-btn" title="Delete Selected">⌫</button>
                <button id="craft-rc-btn" class="helper-btn" title="Tap then touch canvas to Right-Click">Right-Click</button>
                <button id="craft-kb-btn" class="helper-btn" title="Toggle iPad On-Screen Keyboard">⌨️</button>
                <button id="craft-reload-btn" class="helper-btn" title="Check for Offline OTA Update (v${CRAFT_APP_VERSION})">🔄</button>
                <button id="craft-help-btn" class="helper-btn" title="iPadOS Touch & Gesture Guide">?</button>
                <button id="craft-toggle-btn" title="Tap to open tools, or drag to move">⚙️</button>
            `;
            document.body.appendChild(bar);

            const modPad = document.createElement("div");
            modPad.id = "craft-mod-pad";
            modPad.innerHTML = `
                <div class="mod-row">
                    <span id="craft-mod-drag" class="mod-drag" title="Drag Modifier Pad">⠿</span>
                    <button data-mod="shift" title="Tap to lock or Hold while drawing (Shift)">⇧ Shift</button>
                    <button data-mod="ctrl" title="Tap to lock or Hold (Ctrl / Cmd)">⌘ Ctrl</button>
                    <button data-mod="alt" title="Tap to lock or Hold (Alt / Option)">⌥ Alt</button>
                    <button data-mod="space" title="Tap to lock or Hold to Pan (Space)">␣ Pan</button>
                </div>
                <div class="mod-row">
                    <button class="quick-btn" data-act="copy" title="Copy (Cmd+C)">Copy</button>
                    <button class="quick-btn" data-act="paste" title="Paste (Cmd+V)">Paste</button>
                    <button class="quick-btn" data-act="save" title="Save (Cmd+S)">Save</button>
                    <button class="quick-btn" data-act="fit" title="Zoom to Fit (Cmd+0)">Fit</button>
                    <button class="quick-btn" data-act="all" title="Select All (Cmd+A)">All</button>
                    <button class="quick-btn" data-act="cmdk" title="Command Palette (Cmd+K)">⌘K</button>
                </div>
            `;
            document.body.appendChild(modPad);

            const kbBar = document.createElement("div");
            kbBar.id = "craft-kb-bar";
            kbBar.innerHTML = `
                <input id="craft-kb-input" type="text" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" enterkeyhint="done" placeholder="Type text or key…">
                <button type="button" data-kbkey="Escape">Esc</button>
                <button type="button" data-kbkey="Tab">Tab</button>
                <button type="button" data-kbkey="ArrowLeft">←</button>
                <button type="button" data-kbkey="ArrowRight">→</button>
                <button type="button" data-kbkey="Enter">↵</button>
                <button type="button" id="craft-kb-done" class="kb-done">Done</button>
            `;
            document.body.appendChild(kbBar);

            const rcRing = document.createElement("div");
            rcRing.id = "craft-rc-ring";
            document.body.appendChild(rcRing);

            const helpModal = document.createElement("div");
            helpModal.id = "craft-help-modal";
            helpModal.innerHTML = `
                <div id="craft-help-card">
                    <h3><span>iPadOS Pro Controls</span><span style="font-size:11px;color:#7fb0ff;font-weight:600;">v${CRAFT_APP_VERSION}</span></h3>
                    <ul>
                        <li><strong>2-Finger Tap / 3-Finger Tap:</strong> Instant Undo / Redo</li>
                        <li><strong>2-Finger Drag / Pinch:</strong> Smooth canvas Pan &amp; cursor-centered Zoom</li>
                        <li><strong>Long-Press (1 Finger):</strong> Opens desktop Right-Click menu (Pencil-safe)</li>
                        <li><strong>⌘ Pad (Shift / Ctrl / Alt / Space):</strong> Hold with thumb while drawing or tap to lock (Shift+Click, Alt+Drag), plus Copy, Paste, Save, Fit &amp; ⌘K</li>
                        <li><strong>⌨️ Keyboard Bar:</strong> Stays open reliably for typing text, tool shortcuts, Esc, Tab &amp; Arrows</li>
                        <li><strong>Apple Pencil Double-Tap:</strong> Switches Eraser / Brush / Eyedropper</li>
                        <li><strong>Magic Keyboard &amp; Mouse:</strong> Dock auto-fades out of your way automatically</li>
                    </ul>
                    <button id="craft-help-close" type="button">Got It</button>
                </div>
            `;
            document.body.appendChild(helpModal);

            // Strict bubble-phase event barrier: prevents ANY tap/drag inside our overlays from leaking to eframe
            const OVERLAY_BLOCKED_EVENTS = [
                "pointerdown", "pointermove", "pointerup",
                "mousedown", "mousemove", "mouseup",
                "touchstart", "touchmove", "touchend",
                "click", "contextmenu", "wheel"
            ];
            [bar, modPad, kbBar, helpModal].forEach(function(panel) {
                OVERLAY_BLOCKED_EVENTS.forEach(function(evtName) {
                    panel.addEventListener(evtName, function(e) {
                        e.stopPropagation();
                    });
                });
            });

            function isOverlayTarget(el) {
                return Boolean(el && (bar.contains(el) || modPad.contains(el) || kbBar.contains(el) || helpModal.contains(el)));
            }

            let hardwareDesktopConnected = false;
            window.__craftSetHardwareInput = function(hasKeyboard, hasMouse) {
                hardwareDesktopConnected = Boolean(hasKeyboard || hasMouse);
                bar.classList.toggle("desktop-subtle", hardwareDesktopConnected);
            };
            window.__craftSetUpdateBadge = function(hasUpdate) {
                bar.classList.toggle("has-update", Boolean(hasUpdate));
            };

            function clampElToViewport(el, minTop) {
                if (el.style.left && el.style.left !== "auto") {
                    const rect = el.getBoundingClientRect();
                    const maxLeft = Math.max(6, window.innerWidth - rect.width - 6);
                    const maxTop = Math.max(minTop, window.innerHeight - rect.height - 6);
                    el.style.left = Math.min(Math.max(6, parseFloat(el.style.left) || 6), maxLeft) + "px";
                    el.style.top = Math.min(Math.max(minTop, parseFloat(el.style.top) || minTop), maxTop) + "px";
                }
            }
            function clampBarToViewport() {
                clampElToViewport(bar, 6);
                clampElToViewport(modPad, 6);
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
            const modBtn = document.getElementById("craft-mod-btn");
            const undoBtn = document.getElementById("craft-undo-btn");
            const redoBtn = document.getElementById("craft-redo-btn");
            const delBtn = document.getElementById("craft-del-btn");
            const rcBtn = document.getElementById("craft-rc-btn");
            const kbBtn = document.getElementById("craft-kb-btn");
            const reloadBtn = document.getElementById("craft-reload-btn");
            const helpBtn = document.getElementById("craft-help-btn");
            const toggleBtn = document.getElementById("craft-toggle-btn");
            const modDrag = document.getElementById("craft-mod-drag");
            const helpClose = document.getElementById("craft-help-close");

            // Virtual Hold-or-Toggle Modifiers (Shift / Ctrl / Alt / Space)
            const MOD_KEYS = {
                shift: { key: "Shift", code: "ShiftLeft", keyCode: 16 },
                ctrl:  { key: "Control", code: "ControlLeft", keyCode: 17 },
                alt:   { key: "Alt", code: "AltLeft", keyCode: 18 },
                space: { key: " ", code: "Space", keyCode: 32 }
            };
            const modActive = { shift: false, ctrl: false, alt: false, space: false };

            // Patch MouseEvent.prototype modifier getters so eframe's mousedown/mousemove sees active ⌘ Pad
            // virtual modifiers (Shift+Click multi-select, Alt+Drag duplicate, Cmd+Click) without touching physical keys.
            try {
                [
                    ["shiftKey", "shift"],
                    ["ctrlKey", "ctrl"],
                    ["metaKey", "ctrl"],
                    ["altKey", "alt"]
                ].forEach(function(pair) {
                    const prop = pair[0], modKey = pair[1];
                    const desc = Object.getOwnPropertyDescriptor(MouseEvent.prototype, prop);
                    if (desc && desc.get && desc.configurable) {
                        const origGet = desc.get;
                        Object.defineProperty(MouseEvent.prototype, prop, {
                            configurable: true,
                            enumerable: desc.enumerable,
                            get: function() { return Boolean(origGet.call(this) || modActive[modKey]); }
                        });
                    }
                });
            } catch (e) {}

            function setModifierState(name, active) {
                const spec = MOD_KEYS[name];
                if (!spec || modActive[name] === active) return;
                modActive[name] = active;
                const btn = modPad.querySelector('button[data-mod="' + name + '"]');
                if (btn) btn.classList.toggle("active", active);
                const target = document.querySelector("canvas") || window;
                const opts = {
                    key: spec.key, code: spec.code, keyCode: spec.keyCode, which: spec.keyCode,
                    shiftKey: modActive.shift, ctrlKey: modActive.ctrl, metaKey: modActive.ctrl, altKey: modActive.alt,
                    bubbles: true, cancelable: true
                };
                target.dispatchEvent(new KeyboardEvent(active ? "keydown" : "keyup", opts));
                if (name === "ctrl") {
                    target.dispatchEvent(new KeyboardEvent(active ? "keydown" : "keyup", {
                        ...opts, key: "Meta", code: "MetaLeft", keyCode: 91, which: 91
                    }));
                }
            }

            function releaseAllModifiers() {
                ["shift", "ctrl", "alt", "space"].forEach(function(m) { setModifierState(m, false); });
            }
            window.addEventListener("blur", releaseAllModifiers);
            document.addEventListener("visibilitychange", function() {
                if (document.hidden) releaseAllModifiers();
            });

            modPad.querySelectorAll("button[data-mod]").forEach(function(btn) {
                const name = btn.getAttribute("data-mod");
                let downAt = 0;
                let wasActiveAtDown = false;
                btn.addEventListener("pointerdown", function(e) {
                    e.stopPropagation();
                    e.preventDefault();
                    downAt = Date.now();
                    wasActiveAtDown = modActive[name];
                    if (!wasActiveAtDown) {
                        setModifierState(name, true);
                        triggerHaptic("selection");
                    }
                });
                btn.addEventListener("pointerup", function(e) {
                    e.stopPropagation();
                    e.preventDefault();
                    const heldMs = Date.now() - downAt;
                    if (wasActiveAtDown) {
                        setModifierState(name, false);
                        triggerHaptic("selection");
                    } else if (heldMs > 240) {
                        // Momentary thumb-hold released automatically
                        setModifierState(name, false);
                    }
                });
                btn.addEventListener("pointercancel", function() {
                    if (!wasActiveAtDown) setModifierState(name, false);
                });
            });

            modPad.querySelectorAll("button[data-act]").forEach(function(btn) {
                btn.addEventListener("pointerdown", function(e) {
                    e.stopPropagation();
                    e.preventDefault();
                    const act = btn.getAttribute("data-act");
                    triggerHaptic("light");
                    if (act === "copy") { sendKeyShortcut("c", "KeyC", 67, true, false); showToast("📋 Copy"); }
                    else if (act === "paste") { sendKeyShortcut("v", "KeyV", 86, true, false); showToast("📋 Paste"); }
                    else if (act === "save") { sendKeyShortcut("s", "KeyS", 83, true, false); showToast("💾 Save"); }
                    else if (act === "fit") { sendKeyShortcut("0", "Digit0", 48, true, false); showToast("🔍 Fit View"); }
                    else if (act === "all") { sendKeyShortcut("a", "KeyA", 65, true, false); showToast("☑️ Select All"); }
                    else if (act === "cmdk") { sendKeyShortcut("k", "KeyK", 75, true, false); showToast("⌘K Commands"); }
                });
            });

            // Draggable Modifier Pad handle
            let modDragStart = null;
            modDrag.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                modDrag.setPointerCapture(e.pointerId);
                const rect = modPad.getBoundingClientRect();
                modDragStart = { x: e.clientX, y: e.clientY, left: rect.left, top: rect.top };
            });
            modDrag.addEventListener("pointermove", function(e) {
                if (!modDragStart) return;
                const rect = modPad.getBoundingClientRect();
                modPad.style.left = Math.min(Math.max(6, modDragStart.left + (e.clientX - modDragStart.x)), window.innerWidth - rect.width - 6) + "px";
                modPad.style.top = Math.min(Math.max(6, modDragStart.top + (e.clientY - modDragStart.y)), window.innerHeight - rect.height - 6) + "px";
                modPad.style.bottom = "auto";
            });
            modDrag.addEventListener("pointerup", function(e) {
                if (!modDragStart) return;
                e.stopPropagation();
                modDragStart = null;
            });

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
                    triggerHaptic("selection");
                }
                dragStart = null;
                didDragPill = false;
            });

            if (homeBtn) {
                homeBtn.addEventListener("pointerdown", function(e) {
                    e.stopPropagation();
                    e.preventDefault();
                    releaseAllModifiers();
                    triggerHaptic("light");
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftReturnHome) {
                        window.webkit.messageHandlers.craftReturnHome.postMessage({});
                    }
                });
            }
            modBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                const isOpen = modPad.classList.toggle("open");
                modBtn.classList.toggle("active", isOpen);
                if (!isOpen) releaseAllModifiers();
                clampElToViewport(modPad, 6);
                triggerHaptic("selection");
            });
            undoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                sendKeyShortcut("z", "KeyZ", 90, true, false);
                triggerHaptic("light");
                showToast("↩️ Undo");
            });
            redoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                // macOS / eframe standard Redo is Cmd+Shift+Z
                sendKeyShortcut("z", "KeyZ", 90, true, true);
                triggerHaptic("light");
                showToast("↪️ Redo");
            });
            delBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                // Single macOS Backspace/Delete key (avoids double-deleting characters or layers)
                sendKeyShortcut("Backspace", "Backspace", 8, false, false);
                triggerHaptic("light");
            });
            rcBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                isRightClickArmed = !isRightClickArmed;
                rcBtn.classList.toggle("active", isRightClickArmed);
                triggerHaptic("selection");
                if (isRightClickArmed) showToast("Tap canvas to Right-Click");
            });

            // Dedicated Floating Keyboard Input Bar (immune to eframe's #egui_text_agent.blur())
            const kbInput = document.getElementById("craft-kb-input");
            const kbDone = document.getElementById("craft-kb-done");

            function forwardCharToApp(ch) {
                const target = document.querySelector("canvas") || window;
                const upper = ch.toUpperCase();
                const isLetter = upper >= "A" && upper <= "Z";
                const isDigit = ch >= "0" && ch <= "9";
                const code = isLetter ? ("Key" + upper) : (isDigit ? ("Digit" + ch) : (ch === " " ? "Space" : ""));
                const keyCode = ch.charCodeAt(0);
                const opts = {
                    key: ch, code: code, keyCode: keyCode, which: keyCode,
                    shiftKey: modActive.shift || (ch !== ch.toLowerCase() && ch === upper),
                    ctrlKey: modActive.ctrl, metaKey: modActive.ctrl, altKey: modActive.alt,
                    bubbles: true, cancelable: true
                };
                target.dispatchEvent(new KeyboardEvent("keydown", opts));
                setTimeout(function() {
                    target.dispatchEvent(new KeyboardEvent("keyup", opts));
                }, 15);
            }

            function closeKeyboardBar() {
                kbBar.classList.remove("open");
                kbBtn.classList.remove("active");
                kbInput.blur();
            }

            kbBtn.addEventListener("click", function(e) {
                e.stopPropagation();
                if (kbBar.classList.contains("open")) {
                    closeKeyboardBar();
                } else {
                    kbBar.classList.add("open");
                    kbBtn.classList.add("active");
                    kbInput.value = "";
                    // Focus synchronously inside genuine click user-gesture so iPadOS keeps software keyboard open
                    kbInput.focus();
                    triggerHaptic("selection");
                }
            });

            kbDone.addEventListener("click", function(e) {
                e.stopPropagation();
                closeKeyboardBar();
                triggerHaptic("selection");
            });

            kbBar.querySelectorAll("button[data-kbkey]").forEach(function(btn) {
                btn.addEventListener("pointerdown", function(e) {
                    e.stopPropagation();
                    e.preventDefault(); // Keep keyboard open while tapping Esc/Tab/Arrows/Enter
                    const k = btn.getAttribute("data-kbkey");
                    const map = {
                        Escape: ["Escape", "Escape", 27],
                        Tab: ["Tab", "Tab", 9],
                        ArrowLeft: ["ArrowLeft", "ArrowLeft", 37],
                        ArrowRight: ["ArrowRight", "ArrowRight", 39],
                        Enter: ["Enter", "Enter", 13]
                    };
                    const spec = map[k];
                    if (spec) {
                        sendKeyShortcut(spec[0], spec[1], spec[2], false, false);
                        triggerHaptic("light");
                    }
                });
            });

            kbInput.addEventListener("keydown", function(e) {
                e.stopPropagation();
                const specialMap = {
                    Backspace: ["Backspace", "Backspace", 8],
                    Enter: ["Enter", "Enter", 13],
                    Escape: ["Escape", "Escape", 27],
                    Tab: ["Tab", "Tab", 9],
                    ArrowLeft: ["ArrowLeft", "ArrowLeft", 37],
                    ArrowRight: ["ArrowRight", "ArrowRight", 39],
                    ArrowUp: ["ArrowUp", "ArrowUp", 38],
                    ArrowDown: ["ArrowDown", "ArrowDown", 40]
                };
                if (specialMap[e.key]) {
                    e.preventDefault();
                    const s = specialMap[e.key];
                    sendKeyShortcut(s[0], s[1], s[2], false, false);
                }
            });
            kbInput.addEventListener("keyup", function(e) { e.stopPropagation(); });
            function flushKeyboardInput(rawText) {
                if (!rawText) return;
                kbInput.value = "";
                for (let i = 0; i < rawText.length; i++) {
                    forwardCharToApp(rawText[i]);
                }
            }
            kbInput.addEventListener("input", function(e) {
                e.stopPropagation();
                if (e.isComposing) return;
                flushKeyboardInput(kbInput.value || e.data || "");
            });
            kbInput.addEventListener("compositionend", function(e) {
                e.stopPropagation();
                flushKeyboardInput(kbInput.value || e.data || "");
            });

            reloadBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                triggerHaptic("light");
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftCheckUpdate) {
                    window.webkit.messageHandlers.craftCheckUpdate.postMessage({});
                } else {
                    window.location.reload();
                }
            });

            helpBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                e.preventDefault();
                helpModal.classList.add("open");
                triggerHaptic("selection");
            });
            helpClose.addEventListener("click", function(e) {
                e.stopPropagation();
                helpModal.classList.remove("open");
            });
            helpModal.addEventListener("click", function(e) {
                if (e.target === helpModal) helpModal.classList.remove("open");
            });

            function dispatchRightClickAt(target, clientX, clientY, screenX, screenY) {
                const canvas = document.querySelector("canvas") || target;
                const moveOpts = {
                    bubbles: true,
                    cancelable: true,
                    clientX: clientX,
                    clientY: clientY,
                    screenX: screenX || clientX,
                    screenY: screenY || clientY,
                    button: 0,
                    buttons: 0
                };
                const downOpts = { ...moveOpts, button: 2, buttons: 2 };
                // Move pointer first so eframe/egui updates hover coordinates before secondary button press
                canvas.dispatchEvent(new MouseEvent("mousemove", moveOpts));
                canvas.dispatchEvent(new MouseEvent("mousedown", downOpts));
                canvas.dispatchEvent(new MouseEvent("contextmenu", downOpts));
                setTimeout(function() {
                    canvas.dispatchEvent(new MouseEvent("mouseup", { ...moveOpts, button: 2, buttons: 0 }));
                }, 35);
            }

            function flashRightClickRing(x, y) {
                rcRing.style.left = x + "px";
                rcRing.style.top = y + "px";
                rcRing.classList.add("pop");
                setTimeout(function() { rcRing.classList.remove("pop"); }, 220);
            }

            // Touch-only Long-Press Right-Click (520ms stationary finger, strictly excluded for mouse & Apple Pencil)
            let longPressTimer = null;
            let longPressOrigin = null;
            let activeTouchPointers = new Set();

            function cancelLongPress() {
                if (longPressTimer) {
                    clearTimeout(longPressTimer);
                    longPressTimer = null;
                }
                longPressOrigin = null;
            }

            window.addEventListener("pointerdown", function(e) {
                // Smart live desktop/touch dock auto-fade
                if (e.pointerType === "mouse") {
                    bar.classList.add("desktop-subtle");
                } else if ((e.pointerType === "touch" || e.pointerType === "pen") && !hardwareDesktopConnected) {
                    bar.classList.remove("desktop-subtle");
                }

                if (isOverlayTarget(e.target)) return;

                if (isRightClickArmed) {
                    isRightClickArmed = false;
                    rcBtn.classList.remove("active");
                    e.stopImmediatePropagation();
                    e.preventDefault();
                    triggerHaptic("medium");
                    flashRightClickRing(e.clientX, e.clientY);
                    dispatchRightClickAt(e.target, e.clientX, e.clientY, e.screenX, e.screenY);
                    return;
                }

                if (e.pointerType === "touch") {
                    activeTouchPointers.add(e.pointerId);
                    if (activeTouchPointers.size === 1 && !modActive.space) {
                        cancelLongPress();
                        const target = e.target;
                        const cx = e.clientX, cy = e.clientY, sx = e.screenX, sy = e.screenY;
                        longPressOrigin = { id: e.pointerId, x: cx, y: cy };
                        longPressTimer = setTimeout(function() {
                            longPressTimer = null;
                            if (activeTouchPointers.size === 1) {
                                triggerHaptic("medium");
                                flashRightClickRing(cx, cy);
                                dispatchRightClickAt(target, cx, cy, sx, sy);
                            }
                        }, 520);
                    } else {
                        cancelLongPress();
                    }
                }
            }, true);

            window.addEventListener("pointermove", function(e) {
                if (longPressOrigin && e.pointerId === longPressOrigin.id) {
                    if (Math.hypot(e.clientX - longPressOrigin.x, e.clientY - longPressOrigin.y) > 10) {
                        cancelLongPress();
                    }
                }
            }, { passive: true });

            function handleTouchPointerEnd(e) {
                if (e.pointerType === "touch") {
                    activeTouchPointers.delete(e.pointerId);
                    if (!longPressOrigin || e.pointerId === longPressOrigin.id) {
                        cancelLongPress();
                    }
                }
            }
            window.addEventListener("pointerup", handleTouchPointerEnd, { passive: true });
            window.addEventListener("pointercancel", handleTouchPointerEnd, { passive: true });

            // Passive 2-Finger Simultaneous Pan + Pinch-Zoom, plus 2-Finger Undo / 3-Finger Redo
            let touchState = null;
            window.addEventListener("touchstart", function(e) {
                if (isOverlayTarget(e.target)) return;
                const count = e.touches.length;
                if (count >= 2) {
                    cancelLongPress();
                    const pts = [];
                    for (let i = 0; i < count; i++) pts.push({ x: e.touches[i].clientX, y: e.touches[i].clientY });
                    const dist = count === 2 ? Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y) : 0;
                    const midX = count === 2 ? (pts[0].x + pts[1].x) / 2 : 0;
                    const midY = count === 2 ? (pts[0].y + pts[1].y) / 2 : 0;
                    touchState = {
                        maxFingers: Math.max(touchState ? touchState.maxFingers : 0, count),
                        startTime: touchState ? touchState.startTime : Date.now(),
                        startPts: pts,
                        lastDist: dist,
                        lastMidX: midX,
                        lastMidY: midY,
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
                        const midX = (x0 + x1) / 2;
                        const midY = (y0 + y1) / 2;
                        const newDist = Math.hypot(x1 - x0, y1 - y0);
                        const deltaDist = touchState.lastDist - newDist;
                        const panDx = midX - touchState.lastMidX;
                        const panDy = midY - touchState.lastMidY;
                        const canvas = document.querySelector("canvas");
                        if (canvas && touchState.maxMove > 10) {
                            if (Math.abs(deltaDist) > 2.5) {
                                canvas.dispatchEvent(new WheelEvent("wheel", {
                                    deltaY: deltaDist * 1.45,
                                    ctrlKey: true,
                                    metaKey: true,
                                    clientX: midX,
                                    clientY: midY,
                                    bubbles: true,
                                    cancelable: true
                                }));
                                touchState.lastDist = newDist;
                            }
                            if (Math.abs(panDx) > 1.5 || Math.abs(panDy) > 1.5) {
                                canvas.dispatchEvent(new WheelEvent("wheel", {
                                    deltaX: -panDx * 1.3,
                                    deltaY: -panDy * 1.3,
                                    ctrlKey: false,
                                    metaKey: false,
                                    clientX: midX,
                                    clientY: midY,
                                    bubbles: true,
                                    cancelable: true
                                }));
                                touchState.lastMidX = midX;
                                touchState.lastMidY = midY;
                            }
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
                            triggerHaptic("light");
                            showToast("↩️ Undo");
                        } else if (touchState.maxFingers === 3) {
                            sendKeyShortcut("z", "KeyZ", 90, true, true);
                            triggerHaptic("light");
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
