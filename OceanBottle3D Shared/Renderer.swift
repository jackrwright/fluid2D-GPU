import CoreVideo
import Foundation
import MetalKit
import QuartzCore
import simd

private struct SimulationParameters {
    var dtCell: SIMD4<Float>
    var gravity: SIMD4<Float>
    var domain: SIMD4<Float>
    var misc: SIMD4<Float>
}

private struct RenderParameters {
    var viewport: SIMD4<Float>
    var gravityTime: SIMD4<Float>
    var water: SIMD4<Float>
    var reflectionLight: SIMD4<Float>
}

private enum LiquidRendererError: Error, LocalizedError {
    case missingMetalDevice
    case missingCommandQueue
    case missingCommandEncoder
    case missingShader(String)
    case missingTexture(String)

    var errorDescription: String? {
        switch self {
        case .missingMetalDevice: return "Metal is unavailable on this device."
        case .missingCommandQueue: return "Unable to create the Metal command queue."
        case .missingCommandEncoder: return "Unable to create a Metal command encoder."
        case .missingShader(let name): return "The Metal shader \(name) could not be loaded."
        case .missingTexture(let name): return "Unable to allocate the \(name) simulation resource."
        }
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    private let gridSize = 40
    private let commandQueue: MTLCommandQueue
    private let computePipelines: [String: MTLComputePipelineState]
    private let renderPipeline: MTLRenderPipelineState
    private let volumeStats: MTLBuffer
    private let surfaceParticles: MTLBuffer
    private let velocity: MTLTexture
    private let velocityAdvected: MTLTexture
    private let projectedVelocity: MTLTexture
    private let velocityScratch: MTLTexture
    private let levelSet: MTLTexture
    private let levelSetAdvected: MTLTexture
    private let levelSetScratch: MTLTexture
    private let renderLevelSet: MTLTexture
    private let pressure: MTLTexture
    private let pressureScratch: MTLTexture
    private let divergence: MTLTexture
    private let fallbackBackground: MTLTexture
    private let inputLock = NSLock()
    private var cameraFrame: CVMetalTexture?
    private var cameraEnabled = false
    private var gravityDirection = SIMD3<Float>(0.0, -1.0, 0.0)
    private var reflectionLightDirection = SIMD3<Float>(-0.55, 0.72, 0.65)
    private var simulationSpeed: Float = 1.0
    private var waterTransparency: Float = 0.65
    private var fillsScreen = true
    private var simulationHalfSize: SIMD3<Float>?
    private var lastFrameTime: CFTimeInterval = 0
    private var elapsedTime: Float = 0
    private var initialized = false

    init(metalKitView: MTKView) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw LiquidRendererError.missingMetalDevice
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw LiquidRendererError.missingCommandQueue
        }
        self.commandQueue = commandQueue
        metalKitView.device = device
        metalKitView.colorPixelFormat = .bgra8Unorm
        metalKitView.clearColor = MTLClearColor(red: 0.008, green: 0.025, blue: 0.045, alpha: 1.0)
        metalKitView.preferredFramesPerSecond = 60
        metalKitView.isPaused = false
        metalKitView.enableSetNeedsDisplay = false

        guard let library = device.makeDefaultLibrary() else {
            throw LiquidRendererError.missingShader("default library")
        }
        let computeNames = [
            "initializeFields", "resizeFields", "clearVolumeCounters", "advectVelocity", "extrapolateVelocity",
            "computeDivergence", "relaxPressure", "projectVelocity",
            "advectLevelSet", "advectSurfaceParticles", "correctLevelSetWithParticles",
            "reinitializeLevelSet", "countVolume", "correctVolume", "smoothRenderLevelSet"
        ]
        var pipelines: [String: MTLComputePipelineState] = [:]
        for name in computeNames {
            guard let function = library.makeFunction(name: name) else {
                throw LiquidRendererError.missingShader(name)
            }
            pipelines[name] = try device.makeComputePipelineState(function: function)
        }
        self.computePipelines = pipelines

        guard let vertex = library.makeFunction(name: "screenVertex"),
              let fragment = library.makeFunction(name: "renderLiquid") else {
            throw LiquidRendererError.missingShader("liquid rendering")
        }
        let renderDescriptor = MTLRenderPipelineDescriptor()
        renderDescriptor.vertexFunction = vertex
        renderDescriptor.fragmentFunction = fragment
        renderDescriptor.colorAttachments[0].pixelFormat = metalKitView.colorPixelFormat
        self.renderPipeline = try device.makeRenderPipelineState(descriptor: renderDescriptor)

        let dimension = 40
        func makeTexture(_ name: String) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = .type3D
            descriptor.pixelFormat = .rgba16Float
            descriptor.width = dimension
            descriptor.height = dimension
            descriptor.depth = dimension
            descriptor.mipmapLevelCount = 1
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw LiquidRendererError.missingTexture(name)
            }
            texture.label = name
            return texture
        }
        self.velocity = try makeTexture("Fluid velocity")
        self.velocityAdvected = try makeTexture("Advected velocity")
        self.projectedVelocity = try makeTexture("Projected velocity")
        self.velocityScratch = try makeTexture("Velocity extrapolation")
        self.levelSet = try makeTexture("Free-surface level set")
        self.levelSetAdvected = try makeTexture("Advected level set")
        self.levelSetScratch = try makeTexture("Level-set reinitialization")
        self.renderLevelSet = try makeTexture("Smoothed render level set")
        self.pressure = try makeTexture("Fluid pressure")
        self.pressureScratch = try makeTexture("Pressure iteration")
        self.divergence = try makeTexture("Velocity divergence")

        let backgroundDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        backgroundDescriptor.usage = .shaderRead
        guard let fallbackBackground = device.makeTexture(descriptor: backgroundDescriptor) else {
            throw LiquidRendererError.missingTexture("fallback background")
        }
        var fallbackPixel: [UInt8] = [11, 6, 2, 255]
        fallbackBackground.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &fallbackPixel, bytesPerRow: 4)
        self.fallbackBackground = fallbackBackground

        guard let stats = device.makeBuffer(length: MemoryLayout<UInt32>.stride * 3, options: .storageModeShared) else {
            throw LiquidRendererError.missingTexture("volume statistics")
        }
        stats.contents().assumingMemoryBound(to: UInt32.self).initialize(repeating: 0, count: 3)
        stats.label = "Free-surface volume counters"
        self.volumeStats = stats

        let particleCount = dimension * dimension * dimension * 2
        guard let particles = device.makeBuffer(length: particleCount * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate) else {
            throw LiquidRendererError.missingTexture("surface particles")
        }
        particles.label = "Particle level-set markers"
        self.surfaceParticles = particles
        super.init()
        metalKitView.delegate = self
    }

    func updateMotion(gravity direction: SIMD3<Float>, reflectionLight: SIMD3<Float>) {
        let length = simd_length(direction)
        guard length > 0.01 else { return }
        inputLock.lock()
        gravityDirection = direction / length
        reflectionLightDirection = reflectionLight
        inputLock.unlock()
    }

    func updateSimulationSpeed(_ speed: Float) {
        inputLock.lock()
        simulationSpeed = speed
        inputLock.unlock()
    }

    func updateWaterTransparency(_ transparency: Float) {
        inputLock.lock()
        waterTransparency = transparency
        inputLock.unlock()
    }

    func setFillsScreen(_ enabled: Bool) {
        inputLock.lock()
        fillsScreen = enabled
        inputLock.unlock()
    }

    func setCameraEnabled(_ enabled: Bool) {
        inputLock.lock()
        cameraEnabled = enabled
        if !enabled { cameraFrame = nil }
        inputLock.unlock()
    }

    func updateCameraFrame(_ frame: CVMetalTexture?) {
        inputLock.lock()
        if cameraEnabled { cameraFrame = frame }
        inputLock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let renderPass = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }
        let aspect = Float(drawableSize.width / drawableSize.height)
        let halfSize = SIMD3<Float>(0.215 * max(aspect, 1), 0.215 * max(1 / aspect, 1), 0.215)
        let domainSize = halfSize * (0.48 / 0.215)
        let domainOrigin = -domainSize / 2
        let cellSize = domainSize / Float(gridSize)

        let now = CACurrentMediaTime()
        let frameTime: Float = lastFrameTime == 0 ? 1.0 / 60.0 : Float(min(max(now - lastFrameTime, 1.0 / 120.0), 1.0 / 30.0))
        lastFrameTime = now
        inputLock.lock()
        let gravity = gravityDirection
        let reflectionLight = reflectionLightDirection
        let speed = simulationSpeed
        let transparency = waterTransparency
        let zoomed = fillsScreen
        let frame = cameraFrame
        inputLock.unlock()
        let dt = frameTime * speed
        elapsedTime += dt

        var parameters = SimulationParameters(
            dtCell: SIMD4<Float>(dt / 2, cellSize.x, cellSize.y, cellSize.z),
            gravity: SIMD4<Float>(gravity.x, gravity.y, gravity.z, 9.81),
            domain: SIMD4<Float>(domainOrigin.x, domainOrigin.y, domainOrigin.z, Float(gridSize)),
            misc: SIMD4<Float>(repeating: 0)
        )

        do {
            if !initialized {
                try encode("initializeFields", textures: [velocity, levelSet, pressure, divergence], parameters: parameters, commandBuffer: commandBuffer, buffers: [volumeStats, surfaceParticles])
            } else if let previous = simulationHalfSize, previous != halfSize {
                parameters.misc = SIMD4<Float>(halfSize.x / previous.x, halfSize.y / previous.y, 0, 0)
                try encode("resizeFields", textures: [velocity, velocityAdvected, pressure], parameters: parameters, commandBuffer: commandBuffer, buffers: [surfaceParticles])
                guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                    throw LiquidRendererError.missingCommandEncoder
                }
                blit.copy(from: velocityAdvected, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: gridSize, height: gridSize, depth: gridSize),
                          to: velocity, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
                parameters.misc = SIMD4<Float>(repeating: 0)
            }
            for _ in 0..<2 {
                try encodeVolumeCounterClear(commandBuffer: commandBuffer)
                try encode("advectVelocity", textures: [velocity, levelSet, velocityAdvected], parameters: parameters, commandBuffer: commandBuffer)
                try encode("computeDivergence", textures: [velocityAdvected, levelSet, divergence], parameters: parameters, commandBuffer: commandBuffer)
                var pressureRead = pressure
                var pressureWrite = pressureScratch
                // Reuse the previous pressure so the iterative solve maintains hydrostatic equilibrium.
                for _ in 0..<60 {
                    try encode("relaxPressure", textures: [pressureRead, divergence, levelSet, pressureWrite], parameters: parameters, commandBuffer: commandBuffer)
                    swap(&pressureRead, &pressureWrite)
                }
                try encode("projectVelocity", textures: [velocityAdvected, pressureRead, levelSet, projectedVelocity], parameters: parameters, commandBuffer: commandBuffer)
                var extendedVelocity = projectedVelocity
                for iteration in 0..<4 {
                    parameters.misc.y = Float(iteration)
                    let output = iteration.isMultiple(of: 2) ? velocityScratch : velocity
                    try encode("extrapolateVelocity", textures: [extendedVelocity, levelSet, output], parameters: parameters, commandBuffer: commandBuffer)
                    extendedVelocity = output
                }
                try encode("advectLevelSet", textures: [velocity, levelSet, levelSetAdvected], parameters: parameters, commandBuffer: commandBuffer)
                try encode("advectSurfaceParticles", textures: [velocity, levelSetAdvected], parameters: parameters, commandBuffer: commandBuffer, buffers: [surfaceParticles])
                try encode("correctLevelSetWithParticles", textures: [levelSetAdvected, levelSetScratch], parameters: parameters, commandBuffer: commandBuffer, buffers: [surfaceParticles])
                try encode("reinitializeLevelSet", textures: [levelSetScratch, levelSetAdvected], parameters: parameters, commandBuffer: commandBuffer)
                try encode("reinitializeLevelSet", textures: [levelSetAdvected, levelSetScratch], parameters: parameters, commandBuffer: commandBuffer)
                try encode("reinitializeLevelSet", textures: [levelSetScratch, levelSetAdvected], parameters: parameters, commandBuffer: commandBuffer)
                try encode("countVolume", textures: [levelSetAdvected], parameters: parameters, commandBuffer: commandBuffer, buffers: [volumeStats])
                try encode("correctVolume", textures: [levelSetAdvected, levelSet], parameters: parameters, commandBuffer: commandBuffer, buffers: [volumeStats])
            }
        } catch {
            NSLog("OceanBottle3D simulation encoding failed: %@", error.localizedDescription)
            return
        }
        do {
            try encode("smoothRenderLevelSet", textures: [levelSet, renderLevelSet], parameters: parameters, commandBuffer: commandBuffer)
        } catch {
            NSLog("OceanBottle3D render level-set encoding failed: %@", error.localizedDescription)
            return
        }

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            NSLog("OceanBottle3D could not create the render encoder.")
            return
        }
        renderEncoder.setRenderPipelineState(renderPipeline)
        renderEncoder.setFragmentTexture(renderLevelSet, index: 0)
        let cameraTexture = frame.flatMap { CVMetalTextureGetTexture($0) }
        renderEncoder.setFragmentTexture(cameraTexture ?? fallbackBackground, index: 1)
        if let frame {
            commandBuffer.addCompletedHandler { [frame] _ in
                _ = frame
            }
        }
        let cameraAspect = cameraTexture.map { Float($0.width) / Float($0.height) } ?? 0
        var renderParameters = RenderParameters(
            viewport: SIMD4<Float>(Float(drawableSize.width), Float(drawableSize.height), aspect, cameraAspect),
            gravityTime: SIMD4<Float>(gravity.x, gravity.y, gravity.z, elapsedTime),
            water: SIMD4<Float>(transparency, zoomed ? 1 : 0, halfSize.x, halfSize.y),
            reflectionLight: SIMD4<Float>(reflectionLight.x, reflectionLight.y, reflectionLight.z, 0)
        )
        renderEncoder.setFragmentBytes(&renderParameters, length: MemoryLayout<RenderParameters>.stride, index: 0)
        renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        renderEncoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        initialized = true
        simulationHalfSize = halfSize
    }

    private func encodeVolumeCounterClear(commandBuffer: MTLCommandBuffer) throws {
        guard let pipeline = computePipelines["clearVolumeCounters"] else {
            throw LiquidRendererError.missingShader("clearVolumeCounters")
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LiquidRendererError.missingCommandEncoder
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(volumeStats, offset: 0, index: 0)
        encoder.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1)
        )
        encoder.endEncoding()
    }

    private func encode(_ name: String,
                        textures: [MTLTexture],
                        parameters: SimulationParameters,
                        commandBuffer: MTLCommandBuffer,
                        buffers: [MTLBuffer] = []) throws {
        guard let pipeline = computePipelines[name] else {
            throw LiquidRendererError.missingShader(name)
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LiquidRendererError.missingCommandEncoder
        }
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<SimulationParameters>.stride, index: 0)
        for (index, buffer) in buffers.enumerated() {
            encoder.setBuffer(buffer, offset: 0, index: index + 1)
        }
        encoder.dispatchThreadgroups(
            MTLSize(width: gridSize / 4, height: gridSize / 4, depth: gridSize / 4),
            threadsPerThreadgroup: MTLSize(width: 4, height: 4, depth: 4)
        )
        encoder.endEncoding()
    }
}
