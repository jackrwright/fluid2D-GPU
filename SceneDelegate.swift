//
//  SceneDelegate.swift
//  fluid2D-GPU
//
//  Created by Jack Wright on 12/21/26.
//  Copyright © 2026 Jack Wright. All rights reserved.
//

import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = (scene as? UIWindowScene) else { return }
        
        let viewController: ViewController
        if UIDevice.current.userInterfaceIdiom == .phone {
            viewController = ViewController(nibName: "ViewController_iPhone", bundle: nil)
        } else {
            viewController = ViewController(nibName: "ViewController_iPad", bundle: nil)
        }

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = viewController
        self.window = window
        window.makeKeyAndVisible()
    }

    // Move your UI life-cycle logic from AppDelegate here:
    func sceneDidBecomeActive(_ scene: UIScene) {}
    func sceneWillResignActive(_ scene: UIScene) {}
    func sceneWillEnterForeground(_ scene: UIScene) {}
    func sceneDidEnterBackground(_ scene: UIScene) {}
}
