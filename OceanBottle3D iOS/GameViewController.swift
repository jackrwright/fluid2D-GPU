import AVFoundation
import CoreMotion
import CoreVideo
import MetalKit
import UIKit
import simd

final class GameViewController: UIViewController, UIGestureRecognizerDelegate {
    private let motionManager = CMMotionManager()
    private let cameraStatusLabel = UILabel()
    private var renderer: Renderer?
    private var cameraFeed: CameraFeed?
    private var isLiveBackgroundEnabled = false
    private var controlsVisible = true
    private var controlViews: [UIView] = []
    private var instructionLabels: [UILabel] = []
    private var lockedInterfaceOrientation: UIInterfaceOrientation?
    private var reflectionLightInReferenceFrame: SIMD3<Double>?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        switch lockedInterfaceOrientation {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .landscape
        }
    }

    @available(iOS 26.0, *)
    override var prefersInterfaceOrientationLocked: Bool {
        lockedInterfaceOrientation != nil
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.008, green: 0.025, blue: 0.045, alpha: 1.0)
        let instructions = addInstructions()

        guard let metalView = view as? MTKView else {
            showRendererError()
            NSLog("OceanBottle3D storyboard view is not an MTKView.")
            return
        }

        do {
            renderer = try Renderer(metalKitView: metalView)
            let zoomButton = addZoomButton(nextTo: instructions)
            addAppearanceControls(nextTo: instructions, avoiding: zoomButton)
            addSpeedControl(nextTo: instructions, below: zoomButton)
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
            if let device = metalView.device {
                do {
                    cameraFeed = try CameraFeed(device: device, frameHandler: { [weak self] frame in
                        self?.renderer?.updateCameraFrame(frame)
                    }, statusHandler: { [weak self] status in
                        DispatchQueue.main.async { self?.showCameraStatus(status) }
                    })
                } catch {
                    NSLog("OceanBottle3D camera setup failed: %@", error.localizedDescription)
                }
            }
            NotificationCenter.default.addObserver(self, selector: #selector(startCameraIfVisible), name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(stopCamera), name: UIApplication.willResignActiveNotification, object: nil)
            startMotionUpdates()
        } catch {
            NSLog("OceanBottle3D renderer initialization failed: %@", error.localizedDescription)
            showRendererError()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startCameraIfVisible()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        for label in instructionLabels where label.bounds.width > 0 {
            if abs(label.preferredMaxLayoutWidth - label.bounds.width) > 0.5 {
                label.preferredMaxLayoutWidth = label.bounds.width
            }
        }
        guard let scene = view.window?.windowScene else { return }
        let orientation: UIInterfaceOrientation
        if #available(iOS 26.0, *) {
            orientation = scene.effectiveGeometry.interfaceOrientation
        } else {
            orientation = scene.interfaceOrientation
        }
        if lockedInterfaceOrientation == nil, orientation.isLandscape {
            lockedInterfaceOrientation = orientation
            setNeedsUpdateOfSupportedInterfaceOrientations()
            if #available(iOS 26.0, *) {
                setNeedsUpdateOfPrefersInterfaceOrientationLocked()
            }
        }
        cameraFeed?.updateOrientation(orientation)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopCamera()
        motionManager.stopDeviceMotionUpdates()
    }

    @objc private func startCameraIfVisible() {
        guard isLiveBackgroundEnabled, isViewLoaded, view.window != nil,
              UIApplication.shared.applicationState == .active else { return }
        guard let cameraFeed else {
            showCameraStatus(.unavailable)
            return
        }
        cameraFeed.start()
    }

    @objc private func stopCamera() {
        cameraFeed?.stop()
        renderer?.updateCameraFrame(nil)
    }

    private func showCameraStatus(_ status: CameraFeed.Status) {
        guard isLiveBackgroundEnabled else {
            cameraStatusLabel.isHidden = true
            return
        }
        switch status {
        case .streaming:
            cameraStatusLabel.isHidden = true
        case .denied:
            cameraStatusLabel.text = String(localized: "Camera access is off. Enable it in Settings to use a live background.", comment: "Message shown when camera permission is denied.")
            cameraStatusLabel.isHidden = false
        case .unavailable:
            cameraStatusLabel.text = String(localized: "Camera unavailable. Showing a simulated background.", comment: "Message shown when the live camera background cannot be started.")
            cameraStatusLabel.isHidden = false
        }
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            if let error {
                NSLog("OceanBottle3D motion update failed: %@", error.localizedDescription)
                return
            }
            guard let self, let motion,
                  let scene = self.view.window?.windowScene else { return }
            let orientation: UIInterfaceOrientation
            if #available(iOS 26.0, *) {
                orientation = scene.effectiveGeometry.interfaceOrientation
            } else {
                orientation = scene.interfaceOrientation
            }
            guard let direction = Self.gravityDirection(motion.gravity, for: orientation) else { return }
            let matrix = motion.attitude.rotationMatrix
            let referenceToDevice = simd_double3x3(rows: [
                SIMD3(matrix.m11, matrix.m12, matrix.m13),
                SIMD3(matrix.m21, matrix.m22, matrix.m23),
                SIMD3(matrix.m31, matrix.m32, matrix.m33)
            ])
            if self.reflectionLightInReferenceFrame == nil {
                let initialLight = SIMD3<Double>(-0.55, 0.72, 0.65)
                let deviceLight = orientation == .landscapeLeft
                    ? SIMD3(-initialLight.y, initialLight.x, initialLight.z)
                    : SIMD3(initialLight.y, -initialLight.x, initialLight.z)
                self.reflectionLightInReferenceFrame = referenceToDevice.transpose * deviceLight
            }
            guard let referenceLight = self.reflectionLightInReferenceFrame else { return }
            let deviceLight = referenceToDevice * referenceLight
            let screenLight = orientation == .landscapeLeft
                ? SIMD3(deviceLight.y, -deviceLight.x, deviceLight.z)
                : SIMD3(-deviceLight.y, deviceLight.x, deviceLight.z)
            self.renderer?.updateMotion(gravity: direction, reflectionLight: SIMD3<Float>(screenLight))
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

    private func addInstructions() -> UIStackView {
        let title = UILabel()
        title.text = String(localized: "Ocean in a Bottle 3D", comment: "Title above the 3D liquid simulation.")
        title.font = .preferredFont(forTextStyle: .title2)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .white
        title.numberOfLines = 0
        title.lineBreakMode = .byWordWrapping
        title.setContentCompressionResistancePriority(.required, for: .vertical)

        let subtitle = UILabel()
        subtitle.text = String(localized: "Tilt your device to move the water.", comment: "Instruction for controlling the liquid simulation by tilting the device.")
        subtitle.font = .preferredFont(forTextStyle: .subheadline)
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.textColor = UIColor.white.withAlphaComponent(0.72)
        subtitle.numberOfLines = 0
        subtitle.lineBreakMode = .byWordWrapping
        subtitle.setContentCompressionResistancePriority(.required, for: .vertical)

        cameraStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        cameraStatusLabel.adjustsFontForContentSizeCategory = true
        cameraStatusLabel.textColor = .white
        cameraStatusLabel.numberOfLines = 0
        cameraStatusLabel.lineBreakMode = .byWordWrapping
        cameraStatusLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        cameraStatusLabel.isHidden = true
        instructionLabels = [title, subtitle, cameraStatusLabel]

        let stack = UIStackView(arrangedSubviews: [title, subtitle, cameraStatusLabel])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 4
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        stack.layer.cornerRadius = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        controlViews.append(stack)
        let preferredLeading = stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20)
        preferredLeading.priority = .defaultLow
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            preferredLeading,
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16)
        ])
        return stack
    }

    private func addAppearanceControls(nextTo instructions: UIView, avoiding zoomButton: UIView) {
        let cameraLabel = UILabel()
        cameraLabel.text = String(localized: "Live background", comment: "Label for the live camera background switch.")
        cameraLabel.font = .preferredFont(forTextStyle: .footnote)
        cameraLabel.adjustsFontForContentSizeCategory = true
        cameraLabel.textColor = .white
        cameraLabel.numberOfLines = 0
        cameraLabel.lineBreakMode = .byWordWrapping
        cameraLabel.textAlignment = .natural
        cameraLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        cameraLabel.isAccessibilityElement = false

        let cameraSwitch = UISwitch()
        cameraSwitch.isOn = false
        cameraSwitch.accessibilityLabel = String(localized: "Live background", comment: "Accessibility label for the live camera background switch.")
        cameraSwitch.addTarget(self, action: #selector(liveBackgroundChanged(_:)), for: .valueChanged)

        let cameraStack = UIStackView(arrangedSubviews: [cameraLabel, cameraSwitch])
        cameraStack.axis = .horizontal
        cameraStack.alignment = .center
        cameraStack.spacing = 8
        cameraStack.isLayoutMarginsRelativeArrangement = true
        cameraStack.layoutMargins = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        cameraStack.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        cameraStack.layer.cornerRadius = 8
        cameraStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cameraStack)
        controlViews.append(cameraStack)

        let transparencyLabel = UILabel()
        transparencyLabel.text = String(localized: "Water transparency", comment: "Label for the water transparency slider.")
        transparencyLabel.font = .preferredFont(forTextStyle: .footnote)
        transparencyLabel.adjustsFontForContentSizeCategory = true
        transparencyLabel.textColor = .white
        transparencyLabel.numberOfLines = 0
        transparencyLabel.lineBreakMode = .byWordWrapping
        transparencyLabel.textAlignment = .center
        transparencyLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        transparencyLabel.isAccessibilityElement = false

        let transparencySlider = UISlider()
        transparencySlider.minimumValue = 0
        transparencySlider.maximumValue = 1
        transparencySlider.value = 0.65
        transparencySlider.minimumTrackTintColor = .systemCyan
        transparencySlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.65)
        transparencySlider.accessibilityLabel = String(localized: "Water transparency", comment: "Accessibility label for the water transparency slider.")
        transparencySlider.addTarget(self, action: #selector(transparencyChanged(_:)), for: .valueChanged)

        let sliderContainer = verticalSliderContainer(for: transparencySlider)
        let stack = UIStackView(arrangedSubviews: [transparencyLabel, sliderContainer])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        stack.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        stack.layer.cornerRadius = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        controlViews.append(stack)
        let preferredCenterY = stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)
        preferredCenterY.priority = .defaultHigh
        let preferredCameraTrailing = cameraStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12)
        preferredCameraTrailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferredCameraTrailing,
            cameraStack.leftAnchor.constraint(greaterThanOrEqualTo: zoomButton.rightAnchor, constant: 12),
            cameraStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            cameraStack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.4),
            cameraStack.leadingAnchor.constraint(greaterThanOrEqualTo: instructions.trailingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preferredCenterY,
            stack.topAnchor.constraint(greaterThanOrEqualTo: cameraStack.bottomAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.35),
            sliderContainer.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor),
            transparencyLabel.widthAnchor.constraint(equalTo: stack.layoutMarginsGuide.widthAnchor),
            instructions.trailingAnchor.constraint(lessThanOrEqualTo: stack.leadingAnchor, constant: -12)
        ])
    }

    @objc private func liveBackgroundChanged(_ sender: UISwitch) {
        isLiveBackgroundEnabled = sender.isOn
        renderer?.setCameraEnabled(sender.isOn)
        cameraStatusLabel.isHidden = true
        if sender.isOn {
            startCameraIfVisible()
        } else {
            stopCamera()
        }
    }

    @objc private func transparencyChanged(_ sender: UISlider) {
        renderer?.updateWaterTransparency(sender.value)
    }

    private func addZoomButton(nextTo instructions: UIView) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        button.setImage(UIImage(systemName: "arrow.down.right.and.arrow.up.left"), for: .selected)
        button.isSelected = true
        updateZoomAccessibilityLabel(button)
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        button.layer.cornerRadius = 8
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: #selector(zoomChanged(_:)), for: .touchUpInside)
        view.addSubview(button)
        controlViews.append(button)
        NSLayoutConstraint.activate([
            button.leftAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leftAnchor, constant: 12),
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
            instructions.leftAnchor.constraint(greaterThanOrEqualTo: button.rightAnchor, constant: 12)
        ])
        return button
    }

    private func addSpeedControl(nextTo instructions: UIView, below zoomButton: UIView) {
        let title = UILabel()
        title.text = String(localized: "Speed", comment: "Label for the liquid simulation speed slider.")
        title.font = .preferredFont(forTextStyle: .caption1)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .white
        title.isAccessibilityElement = false

        let slider = UISlider()
        slider.minimumValue = 1.0 / 3.0
        slider.maximumValue = 1.0
        slider.value = 1.0
        slider.minimumTrackTintColor = .systemCyan
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.65)
        slider.accessibilityLabel = String(localized: "Simulation speed", comment: "Accessibility label for the liquid simulation speed slider.")
        updateSpeedAccessibilityValue(slider)
        slider.addTarget(self, action: #selector(speedChanged(_:)), for: .valueChanged)

        let sliderContainer = verticalSliderContainer(for: slider)
        let stack = UIStackView(arrangedSubviews: [title, sliderContainer])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        stack.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        stack.layer.cornerRadius = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        controlViews.append(stack)
        let preferredCenterY = stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)
        preferredCenterY.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            preferredCenterY,
            stack.topAnchor.constraint(greaterThanOrEqualTo: zoomButton.bottomAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            instructions.leadingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor, constant: 12)
        ])
    }

    private func verticalSliderContainer(for slider: UISlider) -> UIView {
        slider.semanticContentAttribute = .forceLeftToRight
        slider.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        slider.translatesAutoresizingMaskIntoConstraints = false
        let container = UIView()
        container.addSubview(slider)
        let preferredHeight = container.heightAnchor.constraint(equalToConstant: 130)
        preferredHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 44),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            preferredHeight,
            slider.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            slider.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            slider.widthAnchor.constraint(equalTo: container.heightAnchor),
            slider.heightAnchor.constraint(equalToConstant: 44)
        ])
        return container
    }

    @objc private func speedChanged(_ slider: UISlider) {
        renderer?.updateSimulationSpeed(slider.value)
        updateSpeedAccessibilityValue(slider)
    }

    @objc private func zoomChanged(_ sender: UIButton) {
        sender.isSelected.toggle()
        renderer?.setFillsScreen(sender.isSelected)
        updateZoomAccessibilityLabel(sender)
    }

    private func updateZoomAccessibilityLabel(_ button: UIButton) {
        button.accessibilityLabel = button.isSelected
            ? String(localized: "Fit container", comment: "Accessibility label for showing the entire container.")
            : String(localized: "Fill screen", comment: "Accessibility label for enlarging the container to fill the screen.")
    }

    private func updateSpeedAccessibilityValue(_ slider: UISlider) {
        slider.accessibilityValue = Double(slider.value).formatted(.percent.precision(.fractionLength(0)))
    }

    @objc private func toggleControls() {
        controlsVisible.toggle()
        controlViews.forEach { $0.isHidden = !controlsVisible }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var touchedView = touch.view
        while let current = touchedView {
            if current is UIControl { return false }
            touchedView = current.superview
        }
        return true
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

private final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Status {
        case streaming, denied, unavailable
    }

    private enum SetupError: Error {
        case textureCache, camera, input, output
    }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "OceanBottle3D.camera")
    private let textureCache: CVMetalTextureCache
    private let frameHandler: (CVMetalTexture?) -> Void
    private let statusHandler: (Status) -> Void
    private var observers: [NSObjectProtocol] = []
    private var shouldRun = false
    private var configured = false
    private var requestingAccess = false
    private var receivedFrame = false
    private var reportedTextureError = false
    private var orientation: AVCaptureVideoOrientation = .landscapeLeft

    init(device: MTLDevice, frameHandler: @escaping (CVMetalTexture?) -> Void,
         statusHandler: @escaping (Status) -> Void) throws {
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw SetupError.textureCache }
        self.textureCache = cache
        self.frameHandler = frameHandler
        self.statusHandler = statusHandler
        super.init()

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] notification in
            guard let self else { return }
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            NSLog("OceanBottle3D camera runtime error: %@", error?.localizedDescription ?? "Unknown error")
            self.queue.async {
                self.frameHandler(nil)
                self.statusHandler(.unavailable)
            }
        })
        observers.append(center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.frameHandler(nil)
                self.statusHandler(.unavailable)
            }
        })
        observers.append(center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                if self.shouldRun {
                    self.receivedFrame = false
                    if !self.session.isRunning { self.session.startRunning() }
                }
            }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        queue.async {
            self.shouldRun = true
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                self.startAuthorized()
            case .notDetermined:
                guard !self.requestingAccess else { return }
                self.requestingAccess = true
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    self.queue.async {
                        self.requestingAccess = false
                        guard self.shouldRun else { return }
                        if granted { self.startAuthorized() } else { self.statusHandler(.denied) }
                    }
                }
            case .denied, .restricted:
                self.statusHandler(.denied)
            @unknown default:
                self.statusHandler(.unavailable)
            }
        }
    }

    func stop() {
        queue.async {
            self.shouldRun = false
            if self.session.isRunning { self.session.stopRunning() }
            self.frameHandler(nil)
            self.receivedFrame = false
        }
    }

    func updateOrientation(_ interfaceOrientation: UIInterfaceOrientation) {
        let newOrientation: AVCaptureVideoOrientation
        switch interfaceOrientation {
        case .landscapeLeft: newOrientation = .landscapeLeft
        case .landscapeRight: newOrientation = .landscapeRight
        default: return
        }
        queue.async {
            guard self.orientation != newOrientation else { return }
            self.orientation = newOrientation
            self.applyOrientation()
        }
    }

    private func startAuthorized() {
        do {
            if !configured { try configure() }
            applyOrientation()
            if !session.isRunning { session.startRunning() }
            if !session.isRunning {
                NSLog("OceanBottle3D camera session could not start.")
                frameHandler(nil)
                statusHandler(.unavailable)
            }
        } catch {
            NSLog("OceanBottle3D camera configuration failed: %@", String(describing: error))
            frameHandler(nil)
            statusHandler(.unavailable)
        }
    }

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw SetupError.camera
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddInput(input) else { throw SetupError.input }
        guard session.canAddOutput(output) else { throw SetupError.output }
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                kCVPixelBufferMetalCompatibilityKey as String: true]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        configured = true
    }

    private func applyOrientation() {
        guard let connection = output.connection(with: .video), connection.isVideoOrientationSupported else { return }
        connection.videoOrientation = orientation
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard shouldRun, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var frame: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, image, nil, .bgra8Unorm,
                                                                 CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image), 0, &frame)
        guard result == kCVReturnSuccess, let frame else {
            if !reportedTextureError {
                reportedTextureError = true
                NSLog("OceanBottle3D could not create a camera texture: %d", result)
                frameHandler(nil)
                statusHandler(.unavailable)
            }
            return
        }
        frameHandler(frame)
        if !receivedFrame || reportedTextureError {
            receivedFrame = true
            reportedTextureError = false
            statusHandler(.streaming)
        }
    }
}
