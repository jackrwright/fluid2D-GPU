import SwiftUI
import MetalKit
import CoreMotion

struct ContentView: View {
    var body: some View {
        ZStack {
            BottleView()
                .ignoresSafeArea()
                .accessibilityLabel(Text("An ocean in a glass bottle"))
                .accessibilityHint(Text("Tilt your iPhone to move the water."))

            VStack(spacing: 8) {
                Text("Ocean in a Bottle")
                    .font(.title2.weight(.semibold))
                Text("A little sea, wherever you go.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text("Tilt your iPhone to move the water")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding()
            .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
    }
}

private struct BottleView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> BottleViewController {
        BottleViewController()
    }

    func updateUIViewController(_ controller: BottleViewController, context: Context) {}
}

private let splashParticleCount = 64

private final class StableFluidSolver {
    private struct Parameters {
        var dt: Float
        var gravity: SIMD2<Float>
        var viscosityAlpha: Float
        var viscosityBeta: Float
    }

    private struct SplashParticle {
        var position: SIMD2<Float>
        var velocity: SIMD2<Float>
        var age: Float
        var lifetime: Float
        var radius: Float
        var kind: Float
    }

    private struct ParticleParameters {
        var dt: Float
        var gravity: SIMD2<Float>
        var time: Float
        var spawnEnergy: Float
    }

    private struct LevelSetParameters {
        var dt: Float
        var gravity: SIMD2<Float>
        var cellSize: Float
        var temporalSmoothing: Float
        var hydrostaticRelaxation: Float
    }

    private let particleCount = splashParticleCount
    private let gridSize = 128
    private let clearPipeline: MTLComputePipelineState
    private let initializePipeline: MTLComputePipelineState
    private let advectPipeline: MTLComputePipelineState
    private let diffusePipeline: MTLComputePipelineState
    private let divergencePipeline: MTLComputePipelineState
    private let jacobiPipeline: MTLComputePipelineState
    private let projectPipeline: MTLComputePipelineState
    private let initializeLevelSetPipeline: MTLComputePipelineState
    private let advectLevelSetPipeline: MTLComputePipelineState
    private let reinitializeLevelSetPipeline: MTLComputePipelineState
    private let clearLevelSetStatsPipeline: MTLComputePipelineState
    private let measureLevelSetPipeline: MTLComputePipelineState
    private let correctLevelSetVolumePipeline: MTLComputePipelineState
    private let particlePipeline: MTLComputePipelineState
    private let levelSetStats: MTLBuffer
    private var particleBufferA: MTLBuffer
    private var particleBufferB: MTLBuffer
    private var particlesAreInBufferA = true
    private let viscosity: Float = 0.0005
    private var velocity: MTLTexture
    private var advected: MTLTexture
    private var diffusionA: MTLTexture
    private var diffusionB: MTLTexture
    private var projected: MTLTexture
    private var divergence: MTLTexture
    private var pressure: MTLTexture
    private var pressureScratch: MTLTexture
    private var levelSet: MTLTexture
    private var levelSetAdvected: MTLTexture
    private var needsReset = true

    init(device: MTLDevice, library: MTLLibrary) throws {
        func makePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else {
                throw RendererError.missingShader(name)
            }
            return try device.makeComputePipelineState(function: function)
        }

        clearPipeline = try makePipeline("fluidClear")
        initializePipeline = try makePipeline("fluidInitialize")
        advectPipeline = try makePipeline("fluidAdvect")
        diffusePipeline = try makePipeline("fluidDiffuse")
        divergencePipeline = try makePipeline("fluidDivergence")
        jacobiPipeline = try makePipeline("fluidJacobi")
        projectPipeline = try makePipeline("fluidProject")
        initializeLevelSetPipeline = try makePipeline("levelSetInitialize")
        advectLevelSetPipeline = try makePipeline("levelSetAdvect")
        reinitializeLevelSetPipeline = try makePipeline("levelSetReinitialize")
        clearLevelSetStatsPipeline = try makePipeline("levelSetClearStats")
        measureLevelSetPipeline = try makePipeline("levelSetMeasure")
        correctLevelSetVolumePipeline = try makePipeline("levelSetCorrectVolume")
        particlePipeline = try makePipeline("updateSplashParticles")

        guard let levelSetStats = device.makeBuffer(length: MemoryLayout<UInt32>.stride * 3, options: .storageModeShared) else {
            throw RendererError.levelSetStatsAllocation
        }
        levelSetStats.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 3)
        self.levelSetStats = levelSetStats

        let particleBufferLength = MemoryLayout<SplashParticle>.stride * particleCount
        guard let particleBufferA = device.makeBuffer(length: particleBufferLength, options: .storageModeShared),
              let particleBufferB = device.makeBuffer(length: particleBufferLength, options: .storageModeShared) else {
            throw RendererError.particleBufferAllocation
        }
        particleBufferA.contents().initializeMemory(as: UInt8.self, repeating: 0, count: particleBufferLength)
        particleBufferB.contents().initializeMemory(as: UInt8.self, repeating: 0, count: particleBufferLength)
        self.particleBufferA = particleBufferA
        self.particleBufferB = particleBufferB

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: gridSize,
            height: gridSize,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        var textures: [MTLTexture] = []
        for _ in 0..<8 {
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw RendererError.textureAllocation
            }
            textures.append(texture)
        }
        velocity = textures[0]
        advected = textures[1]
        diffusionA = textures[2]
        diffusionB = textures[3]
        projected = textures[4]
        divergence = textures[5]
        pressure = textures[6]
        pressureScratch = textures[7]
        guard let levelSet = device.makeTexture(descriptor: descriptor),
              let levelSetAdvected = device.makeTexture(descriptor: descriptor) else {
            throw RendererError.textureAllocation
        }
        self.levelSet = levelSet
        self.levelSetAdvected = levelSetAdvected
    }

    func encodeStep(
        commandBuffer: MTLCommandBuffer,
        dt: Float,
        gravity: SIMD2<Float>,
        time: Float,
        splashEnergy: Float
    ) throws -> (flow: MTLTexture, levelSet: MTLTexture, particles: MTLBuffer) {
        let cellCount = Float(gridSize) * Float(gridSize)
        let diffusionScale = viscosity * max(dt, 0.0001) * cellCount
        let alpha = 1.0 / diffusionScale
        let params = Parameters(
            dt: dt,
            gravity: gravity,
            viscosityAlpha: alpha,
            viscosityBeta: 4 + alpha
        )

        if needsReset {
            for texture in [velocity, advected, diffusionA, diffusionB, projected, divergence, pressure, pressureScratch] {
                try encode(clearPipeline, textures: [texture], params: nil, commandBuffer: commandBuffer)
            }
            try encode(initializePipeline, textures: [velocity], params: nil, commandBuffer: commandBuffer)
            try encodeLevelSetInitialization(commandBuffer: commandBuffer)
            needsReset = false
        }

        try encode(advectPipeline, textures: [velocity, advected], params: params, commandBuffer: commandBuffer)

        var previous = advected
        var output = diffusionA
        for _ in 0..<12 {
            try encode(diffusePipeline, textures: [advected, previous, output], params: params, commandBuffer: commandBuffer)
            if output === diffusionA {
                previous = diffusionA
                output = diffusionB
            } else {
                previous = diffusionB
                output = diffusionA
            }
        }
        let diffused = previous

        try encode(divergencePipeline, textures: [diffused, divergence], params: nil, commandBuffer: commandBuffer)
        try encode(clearPipeline, textures: [pressure], params: nil, commandBuffer: commandBuffer)
        previous = pressure
        output = pressureScratch
        for _ in 0..<30 {
            try encode(jacobiPipeline, textures: [previous, divergence, diffused, output], params: nil, commandBuffer: commandBuffer)
            if output === pressureScratch {
                previous = pressureScratch
                output = pressure
            } else {
                previous = pressure
                output = pressureScratch
            }
        }
        try encode(projectPipeline, textures: [previous, diffused, projected], params: nil, commandBuffer: commandBuffer)
        swap(&velocity, &projected)

        let levelSetParams = LevelSetParameters(
            dt: dt,
            gravity: simd_normalize(gravity),
            cellSize: 0.0048,
            temporalSmoothing: 0.08,
            hydrostaticRelaxation: 0.045
        )
        try encodeLevelSetAdvection(params: levelSetParams, commandBuffer: commandBuffer)
        var levelSetCurrent = levelSetAdvected
        var levelSetOutput = levelSet
        for _ in 0..<4 {
            try encodeLevelSetPass(
                reinitializeLevelSetPipeline,
                input: levelSetCurrent,
                output: levelSetOutput,
                params: levelSetParams,
                commandBuffer: commandBuffer
            )
            swap(&levelSetCurrent, &levelSetOutput)
        }
        try encodeLevelSetStatsReset(commandBuffer: commandBuffer)
        try encodeLevelSetMeasurement(texture: levelSetCurrent, commandBuffer: commandBuffer)
        try encodeLevelSetVolumeCorrection(
            input: levelSetCurrent,
            output: levelSet,
            params: levelSetParams,
            commandBuffer: commandBuffer
        )

        let particleParams = ParticleParameters(dt: dt, gravity: gravity, time: time, spawnEnergy: splashEnergy)
        let particles = try encodeParticles(flowTexture: velocity, levelSetTexture: levelSet, params: particleParams, commandBuffer: commandBuffer)
        return (velocity, levelSet, particles)
    }

    private func encodeLevelSetInitialization(commandBuffer: MTLCommandBuffer) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(initializeLevelSetPipeline)
        encoder.setTexture(levelSet, index: 0)
        encoder.setBuffer(levelSetStats, offset: 0, index: 0)
        let width = initializeLevelSetPipeline.threadExecutionWidth
        let height = max(1, initializeLevelSetPipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreadgroups(
            MTLSize(width: (gridSize + width - 1) / width, height: (gridSize + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeLevelSetAdvection(params: LevelSetParameters, commandBuffer: MTLCommandBuffer) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(advectLevelSetPipeline)
        encoder.setTexture(velocity, index: 0)
        encoder.setTexture(levelSet, index: 1)
        encoder.setTexture(levelSetAdvected, index: 2)
        var params = params
        encoder.setBytes(&params, length: MemoryLayout<LevelSetParameters>.stride, index: 0)
        let width = advectLevelSetPipeline.threadExecutionWidth
        let height = max(1, advectLevelSetPipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreadgroups(
            MTLSize(width: (gridSize + width - 1) / width, height: (gridSize + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeLevelSetPass(
        _ pipeline: MTLComputePipelineState,
        input: MTLTexture,
        output: MTLTexture,
        params: LevelSetParameters,
        commandBuffer: MTLCommandBuffer
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        var params = params
        encoder.setBytes(&params, length: MemoryLayout<LevelSetParameters>.stride, index: 0)
        let width = pipeline.threadExecutionWidth
        let height = max(1, pipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreadgroups(
            MTLSize(width: (gridSize + width - 1) / width, height: (gridSize + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeLevelSetStatsReset(commandBuffer: MTLCommandBuffer) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(clearLevelSetStatsPipeline)
        encoder.setBuffer(levelSetStats, offset: 0, index: 0)
        encoder.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 2, height: 1, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeLevelSetMeasurement(texture: MTLTexture, commandBuffer: MTLCommandBuffer) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(measureLevelSetPipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(levelSetStats, offset: 0, index: 0)
        let width = measureLevelSetPipeline.threadExecutionWidth
        let height = max(1, measureLevelSetPipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreadgroups(
            MTLSize(width: (gridSize + width - 1) / width, height: (gridSize + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeLevelSetVolumeCorrection(
        input: MTLTexture,
        output: MTLTexture,
        params: LevelSetParameters,
        commandBuffer: MTLCommandBuffer
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(correctLevelSetVolumePipeline)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBuffer(levelSetStats, offset: 0, index: 0)
        var params = params
        encoder.setBytes(&params, length: MemoryLayout<LevelSetParameters>.stride, index: 1)
        let width = correctLevelSetVolumePipeline.threadExecutionWidth
        let height = max(1, correctLevelSetVolumePipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreadgroups(
            MTLSize(width: (gridSize + width - 1) / width, height: (gridSize + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encodeParticles(
        flowTexture: MTLTexture,
        levelSetTexture: MTLTexture,
        params: ParticleParameters,
        commandBuffer: MTLCommandBuffer
    ) throws -> MTLBuffer {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(particlePipeline)
        let input = particlesAreInBufferA ? particleBufferA : particleBufferB
        let output = particlesAreInBufferA ? particleBufferB : particleBufferA
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setTexture(flowTexture, index: 0)
        encoder.setTexture(levelSetTexture, index: 1)
        var params = params
        encoder.setBytes(&params, length: MemoryLayout<ParticleParameters>.stride, index: 2)
        let width = particlePipeline.threadExecutionWidth
        let groups = MTLSize(width: (particleCount + width - 1) / width, height: 1, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        encoder.endEncoding()
        particlesAreInBufferA.toggle()
        return output
    }

    private func encode(
        _ pipeline: MTLComputePipelineState,
        textures: [MTLTexture],
        params: Parameters?,
        commandBuffer: MTLCommandBuffer
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RendererError.computeEncoderUnavailable
        }
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        if var params {
            encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        }
        let width = pipeline.threadExecutionWidth
        let height = max(1, pipeline.maxTotalThreadsPerThreadgroup / width)
        let groups = MTLSize(
            width: (gridSize + width - 1) / width,
            height: (gridSize + height - 1) / height,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
    }

    private func swap(_ a: inout MTLTexture, _ b: inout MTLTexture) {
        let temporary = a
        a = b
        b = temporary
    }

    private enum RendererError: Error {
        case missingShader(String)
        case textureAllocation
        case particleBufferAllocation
        case levelSetStatsAllocation
        case computeEncoderUnavailable
    }
}

private final class BottleViewController: UIViewController, MTKViewDelegate {
    private struct Uniforms {
        var resolution: SIMD2<Float>
        var gravity: SIMD2<Float>
        var time: Float
        var waveStrength: Float
    }

    private let motion = CMMotionManager()
    private var metalView: MTKView?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var particleRenderPipeline: MTLRenderPipelineState?
    private var solver: StableFluidSolver?
    private var targetGravity = SIMD2<Float>(0, -1)
    private var angle: Float = -.pi / 2
    private var angularVelocity: Float = 0
    private var elapsed: Float = 0
    private var lastFrame: CFTimeInterval?
    private var isVisible = false
    private var hasShownError = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        do {
            try setupMetal()
        } catch {
            showError(String(localized: "Metal is unavailable on this device.", comment: "Error shown when the ocean renderer cannot start."))
            NSLog("OceanBottle: Metal setup failed: %@", String(describing: error))
        }
        NotificationCenter.default.addObserver(self, selector: #selector(startIfActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: UIApplication.willResignActiveNotification, object: nil)
    }

    private func setupMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "bottleVertex"),
              let fragment = library.makeFunction(name: "bottleFragment"),
              let splashVertex = library.makeFunction(name: "splashParticleVertex"),
              let splashFragment = library.makeFunction(name: "splashParticleFragment") else {
            throw RendererError.unavailable
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let splashDescriptor = MTLRenderPipelineDescriptor()
        splashDescriptor.vertexFunction = splashVertex
        splashDescriptor.fragmentFunction = splashFragment
        splashDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        splashDescriptor.colorAttachments[0].isBlendingEnabled = true
        splashDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        splashDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        splashDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        splashDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let splashPipeline = try device.makeRenderPipelineState(descriptor: splashDescriptor)
        let solver = try StableFluidSolver(device: device, library: library)
        let metalView = MTKView(frame: .zero, device: device)
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.preferredFramesPerSecond = 60
        metalView.isPaused = true
        metalView.delegate = self
        metalView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metalView)
        NSLayoutConstraint.activate([
            metalView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            metalView.topAnchor.constraint(equalTo: view.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.queue = queue
        self.pipeline = pipeline
        self.particleRenderPipeline = splashPipeline
        self.solver = solver
        self.metalView = metalView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        startIfActive()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        stop()
    }

    @objc private func startIfActive() {
        guard isVisible, UIApplication.shared.applicationState == .active, metalView != nil else { return }
        lastFrame = nil
        metalView?.isPaused = false
        guard motion.isAccelerometerAvailable else {
            NSLog("OceanBottle: accelerometer unavailable; using a level water surface")
            return
        }
        guard !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 1.0 / 60.0
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, error in
            guard let self else { return }
            if let error {
                NSLog("OceanBottle: accelerometer error: %@", String(describing: error))
                self.motion.stopAccelerometerUpdates()
                self.showError(String(localized: "Motion data is unavailable. The ocean will no longer respond to tilt.", comment: "Error shown when the accelerometer stops working."))
                return
            }
            guard let acceleration = data?.acceleration else { return }
            let sample = SIMD2<Float>(Float(acceleration.x), Float(acceleration.y))
            if simd_length(sample) > 0.15 {
                self.targetGravity = simd_normalize(sample)
            }
        }
    }

    @objc private func stop() {
        motion.stopAccelerometerUpdates()
        metalView?.isPaused = true
        lastFrame = nil
    }

    private func showError(_ message: String) {
        guard !hasShownError else { return }
        hasShownError = true
        let label = UILabel()
        label.text = message
        label.textColor = .white
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let queue, let pipeline, let particleRenderPipeline, let solver,
              let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor, let commandBuffer = queue.makeCommandBuffer() else { return }
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - (lastFrame ?? now), 0), 1.0 / 30.0))
        lastFrame = now
        elapsed += dt
        let targetAngle = atan2(targetGravity.y, targetGravity.x)
        let difference = atan2(sin(targetAngle - angle), cos(targetAngle - angle))
        angularVelocity += (difference * 8 - angularVelocity * 4.0) * dt
        angle += angularVelocity * dt
        let gravity = SIMD2<Float>(cos(angle), sin(angle))
        let flow: MTLTexture
        let levelSet: MTLTexture
        let splashParticles: MTLBuffer
        do {
            let simulation = try solver.encodeStep(
                commandBuffer: commandBuffer,
                dt: dt,
                gravity: gravity * 1.35,
                time: elapsed,
                splashEnergy: min(abs(angularVelocity) * 1.4, 1.0)
            )
            flow = simulation.flow
            levelSet = simulation.levelSet
            splashParticles = simulation.particles
        } catch {
            NSLog("OceanBottle: fluid solver stopped: %@", String(describing: error))
            motion.stopAccelerometerUpdates()
            view.isPaused = true
            showError(String(localized: "The ocean simulation stopped unexpectedly.", comment: "Error shown when a Metal fluid simulation command encoder cannot be created."))
            return
        }
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = Uniforms(
            resolution: SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height)),
            gravity: gravity,
            time: elapsed,
            waveStrength: 0.002 + min(abs(angularVelocity) * 0.025, 0.014)
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(flow, index: 0)
        encoder.setFragmentTexture(levelSet, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.setRenderPipelineState(particleRenderPipeline)
        encoder.setVertexBuffer(splashParticles, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: splashParticleCount)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { buffer in
            if let error = buffer.error { NSLog("OceanBottle: Metal rendering failed: %@", String(describing: error)) }
        }
        commandBuffer.commit()
    }

    private enum RendererError: Error {
        case unavailable
    }
}
