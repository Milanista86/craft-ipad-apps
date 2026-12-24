import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var rootController: CraftWebViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let controller = CraftWebViewController()
        self.rootController = controller

        let mainWindow = UIWindow(windowScene: windowScene)
        mainWindow.rootViewController = controller
        mainWindow.makeKeyAndVisible()
        self.window = mainWindow

        // Handle files opened directly via iPadOS Files "Open In..." at cold launch
        if let urlContext = connectionOptions.urlContexts.first {
            controller.openExternalFile(at: urlContext.url)
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let urlContext = URLContexts.first else { return }
        rootController?.openExternalFile(at: urlContext.url)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        rootController?.markAsActiveController()
    }
}
