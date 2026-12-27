import MetalKit
import SwiftUI

struct FluidCanvas: UIViewRepresentable {
    let settings: FluidSettings
    let isActive: Bool
    private let medium: FluidSettings.Medium
    private let display: FluidSettings.Display
    private let vorticity: Double
    private let dissipation: Double
    private let diffusion: Double
    private let viscosity: Double
    private let blend: Bool
    private let resetCount: Int
    private let backgroundRevision: Int
    private let background: UIImage?

    init(settings: FluidSettings, isActive: Bool) {
        self.settings = settings
        self.isActive = isActive
        medium = settings.medium
        display = settings.display
        vorticity = settings.vorticity
        dissipation = settings.dissipation
        diffusion = settings.diffusion
        viscosity = settings.viscosity
        blend = settings.blend
        resetCount = settings.resetCount
        backgroundRevision = settings.backgroundRevision
        background = settings.background
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(settings: settings)
    }

    func makeUIView(context: Context) -> FluidMetalView {
        let view = FluidMetalView()
        view.isMultipleTouchEnabled = true
        view.device = MTLCreateSystemDefaultDevice()
        view.preferredFramesPerSecond = 30
        view.delegate = context.coordinator
        context.coordinator.view = view
        guard let device = view.device else {
            Task { @MainActor in settings.error = String(localized: "Metal is not available on this device.") }
            view.isPaused = true
            return view
        }
        do {
            let fluid = try MetalFluid(device: device)
            context.coordinator.fluid = fluid
            fluid.delegate = context.coordinator
        } catch {
            Task { @MainActor in settings.error = error.localizedDescription }
            view.isPaused = true
        }
        return view
    }

    func updateUIView(_ view: FluidMetalView, context: Context) {
        let coordinator = context.coordinator
        guard let fluid = coordinator.fluid else { return }
        fluid.isFire = medium == .fire
        fluid.advectTemperature = medium != .ink
        fluid.kFa = medium == .smoke ? 0.01 : 0
        fluid.kFb = 0.005
        fluid.vorticity = Float(vorticity)
        fluid.dissipation = Float(dissipation)
        fluid.diffusion = Float(diffusion)
        fluid.viscosity = Float(viscosity)
        fluid.blendFactor = blend ? 1 : 0
        fluid.displayChoice = F2D_DISPLAY_CHOICE(rawValue: display.rawValue) ?? .displayDensity
        if coordinator.lastReset != resetCount {
            fluid.reset()
            coordinator.lastReset = resetCount
        }
        if coordinator.lastBackground != backgroundRevision {
            coordinator.lastBackground = backgroundRevision
            do {
                try fluid.setBackgroundImage(background.map(Self.squareImage))
            } catch {
                Task { @MainActor in settings.error = error.localizedDescription }
            }
        }
        if view.isPaused != !isActive {
            coordinator.lastFrame = 0
            view.isPaused = !isActive
        }
    }

    private static func squareImage(_ image: UIImage) -> UIImage {
        let size = CGSize(width: 1024, height: 1024)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let scale = max(size.width / image.size.width, size.height / image.size.height)
            let scaled = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (size.width - scaled.width) / 2,
                                  y: (size.height - scaled.height) / 2,
                                  width: scaled.width, height: scaled.height))
        }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate, @preconcurrency fluidObjectDelegate {
        let settings: FluidSettings
        weak var view: FluidMetalView?
        var fluid: MetalFluid?
        var lastFrame: CFTimeInterval = 0
        var frameDuration: Float = 1 / 30
        var lastReset = 0
        var lastBackground = -1

        init(settings: FluidSettings) {
            self.settings = settings
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            let now = CACurrentMediaTime()
            let elapsed = lastFrame == 0 ? 1.0 / 30.0 : now - lastFrame
            lastFrame = now
            frameDuration = Float(elapsed > 0 && elapsed <= 5.0 / 30.0 ? elapsed : 1.0 / 30.0)
            fluid?.draw(in: view, dt: frameDuration)
        }

        func getExternalInput() {
            guard let view, let fluid, view.bounds.width > 0, view.bounds.height > 0 else { return }
            var red: CGFloat = 1, green: CGFloat = 1, blue: CGFloat = 1, alpha: CGFloat = 1
            UIColor(settings.color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            let scale = view.contentScaleFactor
            for (touch, previous) in view.touchesInProgress {
                let point = touch.location(in: view)
                let x = Float(point.x / view.bounds.width)
                let y = Float(1 - point.y / view.bounds.height)
                guard x >= 0, x <= 1, y >= 0, y <= 1 else { continue }
                if settings.touchMode == .ink {
                    if settings.medium == .ink {
                        fluid.injectColorR(Float(red), g: Float(green), b: Float(blue), atX: x, y: y, withRadius: 0.0005)
                    } else {
                        let radius: Float = view.traitCollection.userInterfaceIdiom == .pad ? 0.001 : 0.003
                        let isFire = settings.medium == .fire
                        fluid.injectSmokeR(isFire ? 1 : Float(red), g: isFire ? 1 : Float(green), b: isFire ? 1 : Float(blue), atX: x, y: y, withTemperature: Float(settings.temperature), andRadius: radius)
                    }
                }
                let factor = CGFloat(frameDuration) * settings.force * scale * 0.5
                fluid.injectVelocityDX(Float((point.x - previous.x) * factor), dy: Float((previous.y - point.y) * factor), atX: x, y: y, withRadius: 0.0005)
                view.touchesInProgress[touch] = point
            }
        }
    }
}

final class FluidMetalView: MTKView {
    var touchesInProgress: [UITouch: CGPoint] = [:]

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { touchesInProgress[touch] = touch.location(in: self) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { touchesInProgress.removeValue(forKey: touch) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }
}
