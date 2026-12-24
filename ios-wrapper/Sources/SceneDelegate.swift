import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var standaloneController: CraftWebViewController?
    private var launcherController: ArtCraftLauncherViewController?

    private var isAllInOneMode: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "CraftAllInOneMode") as? String)?.uppercased() == "YES"
    }

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let mainWindow = UIWindow(windowScene: windowScene)

        if isAllInOneMode {
            let launcher = ArtCraftLauncherViewController()
            self.launcherController = launcher
            let nav = UINavigationController(rootViewController: launcher)
            nav.overrideUserInterfaceStyle = .dark
            mainWindow.rootViewController = nav
        } else {
            let controller = CraftWebViewController()
            self.standaloneController = controller
            mainWindow.rootViewController = controller
        }

        mainWindow.makeKeyAndVisible()
        self.window = mainWindow

        // Handle files opened directly via iPadOS Files "Open In..." at cold launch
        if let urlContext = connectionOptions.urlContexts.first {
            routeExternalFile(urlContext.url)
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let urlContext = URLContexts.first else { return }
        routeExternalFile(urlContext.url)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        standaloneController?.markAsActiveController()
    }

    private func routeExternalFile(_ url: URL) {
        if let launcher = launcherController {
            launcher.openExternalFile(at: url)
        } else {
            standaloneController?.openExternalFile(at: url)
        }
    }
}
