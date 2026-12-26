import UIKit

/// Native iPadOS All-in-One Studio Launcher (ArtCraft-iPad.ipa).
/// Lets users run all 15 desktop ArtCraft apps inside ONE single App ID slot (ideal for free Apple IDs),
/// downloading and caching each app's verified offline WebAssembly bundle on demand into local storage.
final class ArtCraftLauncherViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate {
    private enum FilterMode: Int {
        case all = 0
        case creative = 1
        case office = 2
        case installed = 3
    }

    private let bgColor = UIColor(craftHex: "#0C0D10")
    private let surfaceColor = UIColor(craftHex: "#14161B")
    private let borderColor = UIColor(white: 1.0, alpha: 0.10)

    private var collectionView: UICollectionView!
    private var headerBarStack: UIStackView!
    private var searchBarWidthConstraint: NSLayoutConstraint!
    private var storageSummaryLabel: UILabel!
    private var segmentedControl: UISegmentedControl!
    private var searchBar: UISearchBar!
    private var downloadOverlay: UIView!
    private var downloadTitleLabel: UILabel!
    private var downloadDetailLabel: UILabel!
    private var downloadProgressBar: UIProgressView!

    private var filteredApps: [CraftAppInfo] = CraftAppCatalog.all
    private var iconCache: [String: UIImage] = [:]
    private var availableUpdates: [String: OTABundleManager.RemoteVersionManifest] = [:]
    private var isDownloadingApp = false
    private weak var presentedCraftController: CraftWebViewController?

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = bgColor
        setupNavigationBar()
        setupControls()
        setupCollectionView()
        setupDownloadOverlay()
        applyFilters()
        prefetchIcons()
        checkUpdatesForInstalledApps(userInitiated: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyFilters()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let isNarrow = view.bounds.width < 660
        if headerBarStack != nil {
            headerBarStack.axis = isNarrow ? .vertical : .horizontal
            headerBarStack.alignment = isNarrow ? .fill : .center
            searchBarWidthConstraint?.isActive = !isNarrow
        }
        collectionView?.collectionViewLayout.invalidateLayout()
    }

    // MARK: - UI Setup

    private func setupNavigationBar() {
        title = "ArtCraft Studio"
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = bgColor
        appearance.titleTextAttributes = [.foregroundColor: UIColor.white, .font: UIFont.systemFont(ofSize: 19, weight: .bold)]
        appearance.largeTitleTextAttributes = [.foregroundColor: UIColor.white]
        appearance.shadowColor = borderColor
        navigationController?.navigationBar.standardAppearance = appearance
        navigationController?.navigationBar.scrollEdgeAppearance = appearance
        navigationController?.navigationBar.tintColor = UIColor(craftHex: "#2D81FF")

        let updateBtn = UIBarButtonItem(
            title: "Check Updates",
            style: .plain,
            target: self,
            action: #selector(handleCheckAllUpdates)
        )
        navigationItem.rightBarButtonItem = updateBtn
    }

    private func setupControls() {
        let headerBar = UIStackView()
        headerBar.axis = .horizontal
        headerBar.alignment = .center
        headerBar.spacing = 12
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        segmentedControl = UISegmentedControl(items: ["All (\(CraftAppCatalog.all.count))", "Creative & 3D", "Office & CAD", "Offline"])
        segmentedControl.selectedSegmentIndex = 0
        segmentedControl.selectedSegmentTintColor = UIColor(craftHex: "#2D81FF")
        segmentedControl.setTitleTextAttributes([.foregroundColor: UIColor(white: 0.72, alpha: 1.0)], for: .normal)
        segmentedControl.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
        segmentedControl.addTarget(self, action: #selector(handleFilterChanged), for: .valueChanged)

        searchBar = UISearchBar()
        searchBar.placeholder = "Search apps or formats..."
        searchBar.searchBarStyle = .minimal
        searchBar.delegate = self
        searchBar.translatesAutoresizingMaskIntoConstraints = false

        headerBar.addArrangedSubview(segmentedControl)
        headerBar.addArrangedSubview(searchBar)
        view.addSubview(headerBar)

        storageSummaryLabel = UILabel()
        storageSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        storageSummaryLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        storageSummaryLabel.textColor = UIColor(white: 0.56, alpha: 1.0)
        view.addSubview(storageSummaryLabel)

        let widthConstraint = searchBar.widthAnchor.constraint(equalToConstant: 240)
        widthConstraint.priority = .defaultHigh
        self.searchBarWidthConstraint = widthConstraint
        self.headerBarStack = headerBar

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            headerBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            headerBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            widthConstraint,
            storageSummaryLabel.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 6),
            storageSummaryLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 22),
            storageSummaryLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -22)
        ])

        self.headerBarView = storageSummaryLabel
    }

    private var headerBarView: UIView!

    private func setupCollectionView() {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 14
        layout.sectionInset = UIEdgeInsets(top: 14, left: 20, bottom: 28, right: 20)

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = bgColor
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .onDrag
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(CraftAppCell.self, forCellWithReuseIdentifier: CraftAppCell.reuseId)
        view.addSubview(collectionView)

        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: headerBarView.bottomAnchor, constant: 8),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func setupDownloadOverlay() {
        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        overlay.isHidden = true

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = surfaceColor
        card.layer.cornerRadius = 18
        card.layer.borderWidth = 1
        card.layer.borderColor = borderColor.cgColor

        let titleLbl = UILabel()
        titleLbl.font = .systemFont(ofSize: 17, weight: .bold)
        titleLbl.textColor = .white
        titleLbl.textAlignment = .center

        let detailLbl = UILabel()
        detailLbl.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        detailLbl.textColor = UIColor(white: 0.68, alpha: 1.0)
        detailLbl.textAlignment = .center
        detailLbl.numberOfLines = 2

        let progress = UIProgressView(progressViewStyle: .default)
        progress.progressTintColor = UIColor(craftHex: "#2D81FF")
        progress.trackTintColor = UIColor(white: 1.0, alpha: 0.14)

        let stack = UIStackView(arrangedSubviews: [titleLbl, progress, detailLbl])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(stack)
        overlay.addSubview(card)
        view.addSubview(overlay)

        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 340),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24)
        ])

        self.downloadOverlay = overlay
        self.downloadTitleLabel = titleLbl
        self.downloadDetailLabel = detailLbl
        self.downloadProgressBar = progress
    }

    // MARK: - Filtering & Icon Caching

    @objc private func handleFilterChanged() {
        applyFilters()
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        applyFilters()
    }

    private func applyFilters() {
        let mode = FilterMode(rawValue: segmentedControl.selectedSegmentIndex) ?? .all
        let query = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        filteredApps = CraftAppCatalog.all.filter { app in
            switch mode {
            case .all:
                break
            case .creative:
                if app.category != .creative { return false }
            case .office:
                if app.category != .office { return false }
            case .installed:
                if !OTABundleManager.shared.isOfflineBundleInstalled(appSlug: app.id) { return false }
            }
            if !query.isEmpty {
                let hay = "\(app.name) \(app.subtitle) \(app.extensions.joined(separator: " "))".lowercased()
                return hay.contains(query)
            }
            return true
        }
        let installedApps = CraftAppCatalog.all.filter { OTABundleManager.shared.isOfflineBundleInstalled(appSlug: $0.id) }
        let totalBytes = installedApps.reduce(Int64(0)) { $0 + OTABundleManager.shared.installedSizeBytes(appSlug: $1.id) }
        let totalMB = Double(totalBytes) / (1024.0 * 1024.0)
        if installedApps.isEmpty {
            storageSummaryLabel?.text = "\(CraftAppCatalog.all.count) desktop apps · 1 App ID slot · Tap any app to download for offline use"
        } else {
            let mbText = String(format: "%.1f MB", totalMB)
            storageSummaryLabel?.text = "\(installedApps.count) of \(CraftAppCatalog.all.count) apps offline (\(mbText)) · Long-press any card to update or free space"
        }

        collectionView.reloadData()
    }

    private var iconCacheDir: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("CraftIcons", isDirectory: true)
    }

    private func prefetchIcons() {
        try? FileManager.default.createDirectory(at: iconCacheDir, withIntermediateDirectories: true)
        for app in CraftAppCatalog.all {
            let localIcon = iconCacheDir.appendingPathComponent("\(app.id).png")
            if let data = try? Data(contentsOf: localIcon), let img = UIImage(data: data) {
                iconCache[app.id] = img
                continue
            }
            guard let url = app.iconURL else { continue }
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let self = self, let data = data, let img = UIImage(data: data) else { return }
                try? data.write(to: localIcon, options: .atomic)
                DispatchQueue.main.async {
                    self.iconCache[app.id] = img
                    self.collectionView.reloadData()
                }
            }.resume()
        }
    }

    // MARK: - Downloading, Launching & Updating Apps

    @objc private func handleCheckAllUpdates() {
        checkUpdatesForInstalledApps(userInitiated: true)
    }

    private func checkUpdatesForInstalledApps(userInitiated: Bool) {
        let installed = CraftAppCatalog.all.filter { OTABundleManager.shared.isOfflineBundleInstalled(appSlug: $0.id) }
        if installed.isEmpty {
            if userInitiated {
                showAlert(title: "No Offline Apps Yet", message: "Tap any app card to download it for offline use.")
            }
            return
        }

        let group = DispatchGroup()
        var foundCount = 0
        for app in installed {
            group.enter()
            OTABundleManager.shared.checkForUpdate(appSlug: app.id, namespaced: true) { [weak self] result in
                defer { group.leave() }
                if case .updateAvailable(_, let manifest) = result {
                    self?.availableUpdates[app.id] = manifest
                    foundCount += 1
                } else if case .upToDate = result {
                    self?.availableUpdates.removeValue(forKey: app.id)
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.collectionView.reloadData()
            if userInitiated {
                if foundCount > 0 {
                    self?.showAlert(title: "Updates Available", message: "\(foundCount) app(s) have newer releases ready. Long-press an app card (or tap ⚙️ → 🔄 inside it) to update.")
                } else {
                    self?.showAlert(title: "All Up to Date", message: "All \(installed.count) offline app(s) are running the latest releases.")
                }
            }
        }
    }

    private func openOrDownload(app: CraftAppInfo, externalFileURL: URL? = nil, forceUpdate: Bool = false) {
        if isDownloadingApp { return }

        if !forceUpdate && OTABundleManager.shared.isOfflineBundleInstalled(appSlug: app.id) {
            launchInstalledApp(app, externalFileURL: externalFileURL)
            return
        }

        isDownloadingApp = true
        downloadOverlay.isHidden = false
        downloadTitleLabel.text = forceUpdate ? "Updating \(app.name)" : "Downloading \(app.name)"
        downloadDetailLabel.text = "Fetching manifest…"
        downloadProgressBar.setProgress(0.05, animated: false)

        OTABundleManager.shared.fetchRemoteManifest(appSlug: app.id) { [weak self] manifestResult in
            guard let self = self else { return }
            switch manifestResult {
            case .failure(let error):
                self.isDownloadingApp = false
                self.downloadOverlay.isHidden = true
                self.showAlert(title: "Download Failed", message: "Could not download \(app.name): \(error.localizedDescription)")
            case .success(let manifest):
                let totalMB = Double(manifest.files.reduce(Int64(0)) { $0 + $1.size }) / (1024.0 * 1024.0)
                let sizeLabel = String(format: "%.1f MB", totalMB)
                self.downloadDetailLabel.text = "Downloading v\(manifest.version) (\(sizeLabel))…"
                OTABundleManager.shared.installUpdate(
                    appSlug: app.id,
                    namespaced: true,
                    manifest: manifest,
                    progress: { [weak self] current, total, filename in
                        let frac = Float(current) / Float(max(total, 1))
                        self?.downloadProgressBar.setProgress(frac, animated: true)
                        self?.downloadDetailLabel.text = "v\(manifest.version) · File \(current)/\(total)\n\(filename)"
                    },
                    completion: { [weak self] installResult in
                        guard let self = self else { return }
                        self.isDownloadingApp = false
                        self.downloadOverlay.isHidden = true
                        switch installResult {
                        case .success:
                            self.availableUpdates.removeValue(forKey: app.id)
                            self.applyFilters()
                            self.launchInstalledApp(app, externalFileURL: externalFileURL)
                        case .failure(let error):
                            self.showAlert(title: "Install Failed", message: error.localizedDescription)
                        }
                    }
                )
            }
        }
    }

    private func launchInstalledApp(_ app: CraftAppInfo, externalFileURL: URL?) {
        let vc = CraftWebViewController(appSlug: app.id, appDisplayName: app.name, isAllInOneChild: true)
        vc.modalPresentationStyle = .fullScreen
        vc.onDismissed = { [weak self] in
            self?.applyFilters()
        }
        if let fileURL = externalFileURL {
            vc.openExternalFile(at: fileURL)
        }
        self.presentedCraftController = vc
        present(vc, animated: true)
    }

    // MARK: - Files App "Open In..." Smart Auto-Routing

    func openExternalFile(at url: URL) {
        if let active = presentedCraftController, active.presentingViewController != nil {
            active.openExternalFile(at: url)
            return
        }
        if let matched = CraftAppCatalog.app(forFileExtension: url.pathExtension) {
            openOrDownload(app: matched, externalFileURL: url)
            return
        }
        let sheet = UIAlertController(title: "Open \(url.lastPathComponent)", message: "Choose which ArtCraft app should open this file:", preferredStyle: .actionSheet)
        for app in CraftAppCatalog.all {
            sheet.addAction(UIAlertAction(title: app.name, style: .default) { [weak self] _ in
                self?.openOrDownload(app: app, externalFileURL: url)
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    // MARK: - UICollectionViewDataSource & Delegate

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return filteredApps.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: CraftAppCell.reuseId, for: indexPath) as? CraftAppCell else {
            return UICollectionViewCell()
        }
        let app = filteredApps[indexPath.item]
        let installedVer = OTABundleManager.shared.installedVersion(appSlug: app.id)
        let updateVer = availableUpdates[app.id]?.version
        cell.configure(app: app, icon: iconCache[app.id], installedVersion: installedVer, updateVersion: updateVer)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let app = filteredApps[indexPath.item]
        openOrDownload(app: app)
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        let width = collectionView.bounds.width
        let horizontalPadding: CGFloat = 40
        let spacing: CGFloat = 14
        let cols: CGFloat
        if width >= 1100 {
            cols = 4
        } else if width >= 760 {
            cols = 3
        } else if width >= 500 {
            cols = 2
        } else {
            cols = 1
        }
        let cardWidth = floor((width - horizontalPadding - spacing * (cols - 1)) / cols)
        return CGSize(width: max(180, cardWidth), height: 118)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let app = filteredApps[indexPath.item]
        let isInstalled = OTABundleManager.shared.isOfflineBundleInstalled(appSlug: app.id)

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions: [UIAction] = [
                UIAction(title: isInstalled ? "Open \(app.name)" : "Download & Open", image: UIImage(systemName: "play.fill")) { _ in
                    self?.openOrDownload(app: app)
                }
            ]
            if isInstalled {
                actions.append(UIAction(title: "Update Offline Bundle", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in
                    self?.openOrDownload(app: app, forceUpdate: true)
                })
                let mb = Double(OTABundleManager.shared.installedSizeBytes(appSlug: app.id)) / (1024.0 * 1024.0)
                let sizeStr = String(format: "%.1f MB", mb)
                actions.append(UIAction(title: "Remove Offline Files (\(sizeStr))", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    OTABundleManager.shared.deleteOfflineBundle(appSlug: app.id)
                    self?.availableUpdates.removeValue(forKey: app.id)
                    self?.applyFilters()
                })
            }
            return UIMenu(title: app.name, children: actions)
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - Studio App Card Cell

private final class CraftAppCell: UICollectionViewCell {
    static let reuseId = "CraftAppCell"

    private let accentBar = UIView()
    private let iconView = UIImageView()
    private let fallbackInitialLabel = UILabel()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let statusBadge = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(craftHex: "#14161B")
        contentView.layer.cornerRadius = 16
        contentView.layer.borderWidth = 1
        contentView.layer.borderColor = UIColor(white: 1.0, alpha: 0.09).cgColor
        contentView.clipsToBounds = true

        accentBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(accentBar)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentMode = .scaleAspectFill
        iconView.layer.cornerRadius = 13
        iconView.clipsToBounds = true
        iconView.backgroundColor = UIColor(white: 1.0, alpha: 0.08)

        fallbackInitialLabel.translatesAutoresizingMaskIntoConstraints = false
        fallbackInitialLabel.font = .systemFont(ofSize: 22, weight: .bold)
        fallbackInitialLabel.textColor = .white
        fallbackInitialLabel.textAlignment = .center
        iconView.addSubview(fallbackInitialLabel)

        titleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        titleLabel.textColor = .white

        subtitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        subtitleLabel.textColor = UIColor(white: 0.62, alpha: 1.0)

        statusBadge.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        statusBadge.layer.cornerRadius = 6
        statusBadge.clipsToBounds = true
        statusBadge.textAlignment = .center

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel, statusBadge])
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(iconView)
        contentView.addSubview(textStack)

        NSLayoutConstraint.activate([
            accentBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            accentBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            accentBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            accentBar.heightAnchor.constraint(equalToConstant: 3),

            iconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: 2),
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),

            fallbackInitialLabel.centerXAnchor.constraint(equalTo: iconView.centerXAnchor),
            fallbackInitialLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 13),
            textStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: 2),

            statusBadge.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(app: CraftAppInfo, icon: UIImage?, installedVersion: String?, updateVersion: String?) {
        accentBar.backgroundColor = app.accentColor
        titleLabel.text = app.name
        subtitleLabel.text = app.subtitle

        if let icon = icon {
            iconView.image = icon
            iconView.backgroundColor = .clear
            fallbackInitialLabel.isHidden = true
        } else {
            iconView.image = nil
            iconView.backgroundColor = app.accentColor
            fallbackInitialLabel.text = String(app.name.prefix(1))
            fallbackInitialLabel.isHidden = false
        }

        if let updateVer = updateVersion {
            statusBadge.text = "  Update v\(updateVer)  "
            statusBadge.backgroundColor = UIColor(craftHex: "#2D81FF").withAlphaComponent(0.22)
            statusBadge.textColor = UIColor(craftHex: "#7FB0FF")
        } else if let ver = installedVersion {
            statusBadge.text = "  ✓ Offline · v\(ver)  "
            statusBadge.backgroundColor = UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 0.18)
            statusBadge.textColor = UIColor(red: 0.35, green: 0.90, blue: 0.48, alpha: 1.0)
        } else {
            statusBadge.text = "  Tap to Download  "
            statusBadge.backgroundColor = UIColor(white: 1.0, alpha: 0.08)
            statusBadge.textColor = UIColor(white: 0.70, alpha: 1.0)
        }
    }
}
