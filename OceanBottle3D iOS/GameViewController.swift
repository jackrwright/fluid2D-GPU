import CoreMotion
import MetalKit
import UIKit

final class GameViewController: UIViewController {
    private let motionManager = CMMotionManager()
    private var renderer: Renderer?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .landscape
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.008, green: 0.025, blue: 0.045, alpha: 1.0)
        addInstructions()

        guard let metalView = view as? MTKView else {
            showRendererError()
            NSLog("OceanBottle3D storyboard view is not an MTKView.")
            return
        }

        do {
            renderer = try Renderer(metalKitView: metalView)
            startMotionUpdates()
        } catch {
            NSLog("OceanBottle3D renderer initialization failed: %@", error.localizedDescription)
            showRendererError()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        motionManager.stopDeviceMotionUpdates()
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            if let error {
                NSLog("OceanBottle3D motion update failed: %@", error.localizedDescription)
                return
            }
            guard let self, let gravity = motion?.gravity,
                  let scene = self.view.window?.windowScene else { return }
            let orientation: UIInterfaceOrientation
            if #available(iOS 26.0, *) {
                orientation = scene.effectiveGeometry.interfaceOrientation
            } else {
                orientation = scene.interfaceOrientation
            }
            guard let direction = Self.gravityDirection(gravity, for: orientation) else { return }
            self.renderer?.updateGravityDirection(direction)
        }
    }

    private static func gravityDirection(_ gravity: CMAcceleration, for orientation: UIInterfaceOrientation) -> SIMD3<Float>? {
        switch orientation {
        case .landscapeLeft:
            return SIMD3<Float>(Float(gravity.y), -Float(gravity.x), Float(gravity.z))
        case .landscapeRight:
            return SIMD3<Float>(-Float(gravity.y), Float(gravity.x), Float(gravity.z))
        default:
            return nil
        }
    }

    private func addInstructions() {
        let title = UILabel()
        title.text = String(localized: "Ocean Bottle 3D", comment: "Title above the 3D liquid simulation.")
        title.font = .preferredFont(forTextStyle: .title2)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .white

        let subtitle = UILabel()
        subtitle.text = String(localized: "Tilt your iPhone to move the water.", comment: "Instruction for controlling the liquid simulation by tilting the phone.")
        subtitle.font = .preferredFont(forTextStyle: .subheadline)
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.textColor = UIColor.white.withAlphaComponent(0.72)
        subtitle.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [title, subtitle])
        stack.axis = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16)
        ])
    }

    private func showRendererError() {
        let label = UILabel()
        label.text = String(localized: "The 3D liquid renderer could not be started.", comment: "Error shown when the Metal liquid simulation cannot start.")
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }
}
