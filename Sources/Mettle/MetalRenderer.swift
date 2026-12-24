@_exported import MettleCore
#if canImport(Metal)
import Foundation
import Metal
import MetalPerformanceShaders
import simd

public struct RenderStatistics: Sendable {
    public var vertices: Int = 0
    public var drawCalls: Int = 0
    /// Render passes encoded, including the supersample resolve.
    public var renderPasses: Int = 0
    public var surfaceCount: Int = 0
    /// New offscreen surfaces allocated for this frame (reused surfaces do not count).
    public var surfaceAllocations: Int = 0
    public var gpuMilliseconds: Double = 0
}
private struct Uniforms {
    var transform: simd_float4x4
    var viewportAndSize: SIMD4<Float>
    var color: SIMD4<Float>
    var gradientRow0: SIMD4<Float>
    var gradientRow1: SIMD4<Float>
    var paintInfo: SIMD4<Float>
}
private struct GPUStop { var color: SIMD4<Float>; var info: SIMD4<Float> }
private struct Mesh {
    let buffer: MTLBuffer
    let count: Int
    let bounds: Bounds
}
private struct PreparedDraw { let source: Draw; let mesh: Mesh }
private struct PreparedShadow { let source: Shadow; let contour: Mesh? }
private struct Bounds {
    var low: Point, high: Point
    init(low: Point, high: Point) { self.low = low; self.high = high }
    init(containing points: [Point]) {
        self = points.dropFirst().reduce(Bounds(low:points[0],high:points[0])) { $0.union(Bounds(low:$1,high:$1)) }
    }
    func union(_ other: Bounds?) -> Bounds {
        guard let other else { return self }
        return Bounds(low:Point(min(low.x,other.low.x),min(low.y,other.low.y)),high:Point(max(high.x,other.high.x),max(high.y,other.high.y)))
    }
    func intersection(_ other: Bounds) -> Bounds? {
        let r = Bounds(low:Point(max(low.x,other.low.x),max(low.y,other.low.y)),high:Point(min(high.x,other.high.x),min(high.y,other.high.y)))
        return r.low.x < r.high.x && r.low.y < r.high.y ? r : nil
    }
    func grown(_ x: Double, _ y: Double) -> Bounds { Bounds(low:Point(low.x-x,low.y-y),high:Point(high.x+x,high.y+y)) }
    func scaled(_ by: Double) -> Bounds { Bounds(low:Point(low.x*by,low.y*by),high:Point(high.x*by,high.y*by)) }
    func moved(_ by: Point) -> Bounds { Bounds(low:low+by,high:high+by) }
    func transformed(_ t: Affine) -> Bounds {
        let corners = [low,Point(high.x,low.y),high,Point(low.x,high.y)].map(t.apply)
        return Bounds(containing:corners)
    }
}
private final class PreparedNode {
    let source: Node
    let draws: [PreparedDraw]
    let clip: Mesh?
    let shadows: [PreparedShadow]
    let children: [PreparedNode]
    init(_ source: Node, device: MTLDevice, vertices: inout Int, tolerance: Double) throws {
        self.source = source
        func makeMesh(_ paths: [VectorPath]) throws -> Mesh? {
            let points = try Tessellator().tessellate(paths: paths,tolerance:tolerance)
            if points.isEmpty { return nil }
            vertices += points.count
            guard vertices <= 4_000_000 else { throw SceneError.invalid("Scene exceeds 4 million vertices") }
            let data = points.map {SIMD2<Float>(Float($0.x),Float($0.y))}
            guard let buffer = device.makeBuffer(bytes: data, length: data.count*MemoryLayout<SIMD2<Float>>.stride,
                                                 options: .storageModeShared) else { throw SceneError.gpu("Vertex buffer allocation failed") }
            return Mesh(buffer:buffer,count:data.count,bounds:Bounds(containing:points))
        }
        var draws: [PreparedDraw] = []
        for draw in source.draws { if let mesh = try makeMesh(draw.paths) { draws.append(PreparedDraw(source:draw,mesh:mesh)) } }
        self.draws = draws
        self.clip = try makeMesh(source.clip)
        self.shadows = try (source.shadows ?? []).map { PreparedShadow(source:$0,contour:try makeMesh($0.contour ?? [])) }
        self.children = try source.children.map { try PreparedNode($0,device:device,vertices:&vertices,tolerance:tolerance) }
    }
}
private final class Surface {
    let color: MTLTexture
    /// Canvas pixel at this surface's top left. Shadow surfaces cover only the area they need.
    var origin = SIMD2<Int>(0,0)
    /// Pending reads, plus one while the frame is still building or using it.
    var uses = 0
    /// Recorded in paint order, then encoded as one pass once every sampled surface is finished.
    var operations: [Operation] = []
    /// Samples kept in memory only when a pass had to be split to free the surfaces it samples.
    var savedSamples: MTLTexture?
    var started = false
    /// Written by a compute blur instead of a render pass.
    let blurTarget: Bool
    var usedThisFrame = false
    var width: Int { color.width }
    var height: Int { color.height }
    var bytes: Int { width*height*4 }
    var bounds: Bounds { Bounds(low:Point(Double(origin.x),Double(origin.y)),high:Point(Double(origin.x+width),Double(origin.y+height))) }
    init(color: MTLTexture, blurTarget: Bool = false) { self.color = color; self.blurTarget = blurTarget }
}
private struct ShadowUniforms {
    var color: SIMD4<Float>
    /// Surface pixel to silhouette pixel, then to layer-mask pixel.
    var offsets: SIMD4<Float>
    /// 0 drop, 1 drop hidden behind its layer, 2 inner.
    var mode: SIMD4<Float>
}
private enum Operation {
    case paint(Mesh, Uniforms, [GPUStop])
    case image(Mesh, Uniforms, MTLTexture)
    case composite(Surface, mask: Surface?, alpha: Float)
    case blurred(Surface, place: SIMD4<Float>, MTLScissorRect)
    case shadow(Surface, mask: Surface?, ShadowUniforms, MTLScissorRect)
    var samples: Bool { switch self { case .paint, .image: return false; case .composite, .blurred, .shadow: return true } }
}
/// Shader source compiles once per device, not once per renderer. Pipelines are immutable
/// and thread-safe; the lock lets renderers be created on background threads.
private final class PipelineCache: @unchecked Sendable {
    struct Key: Hashable { let device: UInt64; let vertex, fragment: String; let samples: Int; let blend: Bool }
    static let shared = PipelineCache()
    private let lock = NSLock()
    private var libraries: [UInt64: MTLLibrary] = [:]
    private var pipelines: [Key: MTLRenderPipelineState] = [:]
    func pipeline(_ key: Key, on device: MTLDevice) throws -> MTLRenderPipelineState {
        lock.lock(); defer { lock.unlock() }
        if let cached = pipelines[key] { return cached }
        let library: MTLLibrary
        if let cached = libraries[key.device] { library = cached } else {
            guard let url = Bundle.module.url(forResource:"Mettle",withExtension:"metal",subdirectory:"Shaders") else {
                throw SceneError.gpu("Packaged Metal shader source is missing")
            }
            library = try device.makeLibrary(source:String(contentsOf:url,encoding:.utf8),options:nil)
            libraries[key.device] = library
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name:key.vertex); d.fragmentFunction = library.makeFunction(name:key.fragment)
        d.rasterSampleCount = key.samples
        let c = d.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm; c.isBlendingEnabled = key.blend
        c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let pipeline = try device.makeRenderPipelineState(descriptor:d)
        pipelines[key] = pipeline
        return pipeline
    }
}
private final class FrameResources {
    var surfaces: [Surface] = []
    var rootColor: MTLTexture?
    /// Attachment every unsplit pass resolves from, one pass at a time.
    var sharedSamples: MTLTexture?
    /// The same, for shadow surfaces smaller than the canvas.
    var shadowSamples: [SIMD2<Int>: MTLTexture] = [:]
    /// Output pixels per scene unit, which is how far shadows blur and move.
    var scale = 1.0
    var canvasBytes = 0
    /// Reusable sample storage for split passes. Not counted in the surface budget.
    var splitSamples: [MTLTexture] = []
    var width = 0
    var height = 0
    var surfaceAllocations = 0
    // Each slot owns its fence. A failed encode or an out-of-order completion
    // must never make another frame's textures available for reuse.
    let semaphore = DispatchSemaphore(value: 1)
}

/// All geometry and compositing are rendered with Metal. CoreGraphics only decodes image files. No
/// Core Animation playback, browser, Skia, Rive, Lottie, or frame-video intermediary.
/// Call from ONE thread. SwiftUI integration uses the main thread.
public final class MetalRenderer {
    public let device: MTLDevice
    public let scene: MettleScene
    public let sampleCount: Int
    /// Internal raster dimensions relative to the output (1 or 2).
    /// Scale 2 resolves the larger premultiplied Metal image into the same output size.
    public let rasterScale: Int
    public private(set) var vertexCount: Int
    public private(set) var lastStatistics = RenderStatistics()
    private var root: PreparedNode
    private let curveTolerance: Double
    private var refinement = 0
    private var pendingRefinement = 0
    private var refinementObservers: [() -> Void] = []
    /// Above this, geometry could overflow tile memory.
    private static let denseVertexCount = 1_000_000
    private let queue: MTLCommandQueue
    private let paintPipeline: MTLRenderPipelineState
    private let compositePipeline: MTLRenderPipelineState
    private let resolvePipeline: MTLRenderPipelineState?
    private let shadowPipeline: MTLRenderPipelineState?
    private let blurredPipeline: MTLRenderPipelineState?
    private let imagePipeline: MTLRenderPipelineState?
    private let textures: [String: MTLTexture]
    private var blurs: [Float: MPSImageGaussianBlur] = [:]
    private let slots = [FrameResources(),FrameResources()]
    private var nextSlot = 0
    private let surfaceBudget = 256*1024*1024
    private let splitBudget = 96*1024*1024

    public init(scene: MettleScene, device: MTLDevice? = MTLCreateSystemDefaultDevice(),
                sampleCount requestedSamples: Int = 4, rasterScale: Int = 1, curveTolerance: Double = Tessellator.renderTolerance) throws {
        try SceneDocument(scenes:[scene]).validate()
        if scene.root.hasShadows || scene.root.hasBlur, let device, !MPSSupportsMTLDevice(device) { throw SceneError.gpu("This device cannot blur layers or shadows") }
        guard curveTolerance.isFinite, curveTolerance > 0, requestedSamples > 0,
              [1, 2].contains(rasterScale) else {
            throw SceneError.invalid("Curve tolerance and sample count must be positive and finite; raster scale must be 1 or 2")
        }
        guard let device, let queue = device.makeCommandQueue() else { throw SceneError.gpu("No Metal device/queue") }
        self.device = device; self.queue = queue; self.scene = scene; self.rasterScale = rasterScale
        let samples = device.supportsTextureSampleCount(requestedSamples) ? requestedSamples : 1
        self.sampleCount = samples
        func pipeline(_ vertex: String,_ fragment: String, samples: Int, blend: Bool = true) throws -> MTLRenderPipelineState {
            try PipelineCache.shared.pipeline(.init(device:device.registryID,vertex:vertex,fragment:fragment,samples:samples,blend:blend),on:device)
        }
        self.paintPipeline = try pipeline("fm_vertex","fm_fragment",samples:samples)
        self.compositePipeline = try pipeline("fm_fullscreen","fm_composite",samples:samples)
        self.resolvePipeline = rasterScale == 1 ? nil : try pipeline("fm_fullscreen","fm_downsample",samples:1,blend:false)
        self.shadowPipeline = scene.root.hasShadows ? try pipeline("fm_fullscreen","fm_shadow",samples:samples) : nil
        self.blurredPipeline = scene.root.hasBlur ? try pipeline("fm_fullscreen","fm_blurred",samples:samples) : nil
        self.textures = try ImageTexture.load(scene.images ?? [:],device:device,queue:queue)
        self.imagePipeline = textures.isEmpty ? nil : try pipeline("fm_vertex","fm_image",samples:samples)
        self.curveTolerance = curveTolerance
        (self.root,self.vertexCount) = try Self.prepare(scene,device:device,tolerance:curveTolerance)
    }

    /// Curves are flattened in scene units, so an enlarged scene would show straight segments.
    /// Halve the tolerance until the error is within a quarter of an internal pixel. Never coarsens.
    private func requiredRefinement(for texture: MTLTexture) -> Int {
        let scale = min(Double(texture.width)/scene.width,Double(texture.height)/scene.height)*Double(rasterScale)
        return min(6, max(0, Int(ceil(log2(curveTolerance*scale/0.25)))))
    }
    /// Keeps the current, valid mesh when a finer one fails or would be dense enough to need
    /// ordinary sample storage, whose extra memory could stop a scene that renders now.
    private func install(_ finer: (root: PreparedNode, vertices: Int)?, level: Int) {
        guard level > refinement else { return }
        refinement = level
        if let finer, finer.vertices <= max(vertexCount,Self.denseVertexCount) { root = finer.root; vertexCount = finer.vertices }
    }
    private static func prepare(_ scene: MettleScene, device: MTLDevice, tolerance: Double) throws -> (root: PreparedNode, vertices: Int) {
        var vertices = 0
        return (try PreparedNode(scene.root,device:device,vertices:&vertices,tolerance:tolerance),vertices)
    }
    /// Main thread only. Dense scenes take longer than a frame to refine, so views draw the current
    /// mesh meanwhile; every view still waiting is told when a sharper one is ready.
    func refineInBackground(for texture: MTLTexture, onRefined: @escaping () -> Void) {
        let level = requiredRefinement(for:texture)
        guard level > refinement else { return }
        refinementObservers.append(onRefined)
        guard level > pendingRefinement else { return }
        pendingRefinement = level
        let scene = scene, device = device, tolerance = tolerance(at:level)
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            let finer = try? Self.prepare(scene,device:device,tolerance:tolerance)
            DispatchQueue.main.async {
                guard let self else { return }
                self.install(finer,level:level)
                let observers = self.refinementObservers; self.refinementObservers = []
                observers.forEach { $0() }
            }
        }
    }
    private func tolerance(at level: Int) -> Double { curveTolerance/pow(2,Double(level)) }
    public func makeTarget(width: Int, height: Int) throws -> MTLTexture {
        _ = try rasterSize(width:width,height:height)
        return try makeColorTarget(width:width,height:height)
    }
    /// Transient samples stay in tile memory. Metal fails a frame whose geometry overflows it,
    /// so very dense scenes, the Simulator and non-Apple GPUs keep samples in ordinary memory.
    private var transientSamples: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return device.supportsFamily(.apple2) && vertexCount <= Self.denseVertexCount
        #endif
    }
    private func rasterSize(width: Int, height: Int) throws -> (width: Int, height: Int) {
        guard width > 0, height > 0, width <= 8192/rasterScale, height <= 8192/rasterScale,
              width*height*rasterScale*rasterScale <= 16_777_216 else {
            throw SceneError.invalid("Render target at raster scale \(rasterScale) exceeds 16 megapixels or 8192 on one internal axis")
        }
        return (width*rasterScale, height*rasterScale)
    }
    private func makeColorTarget(width: Int, height: Int, blurTarget: Bool = false) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
        d.usage = blurTarget ? [.shaderRead,.shaderWrite] : [.renderTarget,.shaderRead]; d.storageMode = .private
        guard let t = device.makeTexture(descriptor:d) else { throw SceneError.gpu("Target allocation failed") }
        return t
    }
    private func makeMSAA(width:Int,height:Int,storage:MTLStorageMode) throws -> MTLTexture? {
        if sampleCount == 1 { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
        d.textureType = .type2DMultisample; d.sampleCount = sampleCount
        d.usage = [.renderTarget]; d.storageMode = storage
        guard let t = device.makeTexture(descriptor:d) else { throw SceneError.gpu("MSAA allocation failed") }
        return t
    }
    /// A surface to be composited into `parent`. Finished siblings stay alive until the parent's
    /// pass samples them, so past a limit that pass is split to make them reusable.
    private func acquire(_ frame: FrameResources, parent: Surface, width: Int? = nil, height: Int? = nil, origin: SIMD2<Int>? = nil,
                         blurTarget: Bool = false, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        let width = width ?? parent.width, height = height ?? parent.height, bytes = width*height*4
        func free() -> Surface? {
            frame.surfaces.first { $0.uses == 0 && $0.width == width && $0.height == height && $0.blurTarget == blurTarget }
        }
        func pooledBytes() -> Int { frame.surfaces.reduce(0) { $0+$1.bytes } }
        func claim(_ s: Surface) -> Surface {
            s.uses = 1; s.started = false; s.usedThisFrame = true; s.origin = origin ?? parent.origin; return s
        }
        if free() == nil, pooledBytes()+bytes > splitBudget, parent.operations.contains(where: \.samples) {
            if sampleCount > 1, parent.savedSamples == nil {
                if let i = frame.splitSamples.lastIndex(where: { $0.width == parent.width && $0.height == parent.height }) {
                    parent.savedSamples = frame.splitSamples.remove(at:i)
                } else { parent.savedSamples = try makeMSAA(width:parent.width,height:parent.height,storage:.private); frame.surfaceAllocations += 1 }
            }
            try encode(parent,multisample:parent.savedSamples,last:false,command:command,stats:&stats)
        }
        if let s = free() { return claim(s) }
        let outputBytes = rasterScale == 1 ? 0 : frame.width*frame.height*4
        let sampleBytes = transientSamples ? 0 : frame.shadowSamples.keys.reduce(0) { $0+$1.x*$1.y*4*sampleCount }
        func neededBytes() -> Int { pooledBytes()+bytes+frame.canvasBytes+outputBytes+sampleBytes }
        if neededBytes() > surfaceBudget { frame.surfaces.removeAll { $0.uses == 0 } }
        guard neededBytes() <= surfaceBudget else {
            throw SceneError.gpu("Offscreen surface budget exceeded. Reduce render size or nested isolation/clips/shadows.")
        }
        let s = Surface(color:try makeColorTarget(width:width,height:height,blurTarget:blurTarget),blurTarget:blurTarget)
        frame.surfaces.append(s); frame.surfaceAllocations += 1; return claim(s)
    }
    private func finish(_ surface: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        var samples = surface.savedSamples ?? frame.sharedSamples
        if let shared = samples, shared.width != surface.width || shared.height != surface.height {
            let size = SIMD2(surface.width,surface.height)
            samples = try frame.shadowSamples[size] ?? makeMSAA(width:size.x,height:size.y,storage:transientSamples ? .memoryless : .private)
            frame.shadowSamples[size] = samples
        }
        try encode(surface,multisample:samples,last:true,command:command,stats:&stats)
        if let samples = surface.savedSamples { frame.splitSamples.append(samples); surface.savedSamples = nil }
    }
    /// Encodes everything recorded for `surface` as one pass. Unless that pass was split,
    /// samples never leave the tile and all surfaces share one transient attachment.
    private func encode(_ surface: Surface, multisample: MTLTexture?, last: Bool, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let d = MTLRenderPassDescriptor()
        let c = d.colorAttachments[0]!
        c.texture = multisample ?? surface.color
        c.loadAction = surface.started ? .load : .clear; surface.started = true; c.clearColor = MTLClearColorMake(0,0,0,0)
        if multisample != nil && last { c.resolveTexture = surface.color; c.storeAction = .multisampleResolve }
        else { c.storeAction = .store }
        guard let e = command.makeRenderCommandEncoder(descriptor:d) else { throw SceneError.gpu("Render encoder creation failed") }
        e.setCullMode(.none)
        for operation in surface.operations {
            switch operation {
            case .paint(let mesh, var u, let stops):
                e.setRenderPipelineState(paintPipeline)
                e.setVertexBuffer(mesh.buffer,offset:0,index:0)
                e.setVertexBytes(&u,length:MemoryLayout<Uniforms>.stride,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<Uniforms>.stride,index:0)
                e.setFragmentBytes(stops,length:stops.count*MemoryLayout<GPUStop>.stride,index:1)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:mesh.count)
            case .image(let mesh, var u, let texture):
                guard let imagePipeline else { continue }
                e.setRenderPipelineState(imagePipeline)
                e.setVertexBuffer(mesh.buffer,offset:0,index:0)
                e.setVertexBytes(&u,length:MemoryLayout<Uniforms>.stride,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<Uniforms>.stride,index:0)
                e.setFragmentTexture(texture,index:0)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:mesh.count)
            case .composite(let source, let mask, let alpha):
                e.setRenderPipelineState(compositePipeline)
                e.setFragmentTexture(source.color,index:0); e.setFragmentTexture(mask?.color ?? source.color,index:1)
                var options = SIMD4<Float>(alpha,mask == nil ? 0 : 1,0,0)
                e.setFragmentBytes(&options,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                // Sampled for the last time: later passes may overwrite it.
                source.uses -= 1; mask?.uses -= 1
            case .blurred(let source, var place, let area):
                guard let blurredPipeline else { continue }
                e.setRenderPipelineState(blurredPipeline)
                e.setFragmentTexture(source.color,index:0)
                e.setFragmentBytes(&place,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                e.setScissorRect(area)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                e.setScissorRect(MTLScissorRect(x:0,y:0,width:surface.width,height:surface.height))
                source.uses -= 1
            case .shadow(let blurred, let mask, var u, let area):
                guard let shadowPipeline else { continue }
                e.setRenderPipelineState(shadowPipeline)
                e.setFragmentTexture(blurred.color,index:0); e.setFragmentTexture(mask?.color ?? blurred.color,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<ShadowUniforms>.stride,index:0)
                e.setScissorRect(area)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                e.setScissorRect(MTLScissorRect(x:0,y:0,width:surface.width,height:surface.height))
                blurred.uses -= 1; mask?.uses -= 1
            }
        }
        e.endEncoding(); stats.renderPasses += 1; stats.drawCalls += surface.operations.count
        surface.operations.removeAll(keepingCapacity:true)
    }
    private func draw(_ mesh: Mesh, paint: Paint, size: Point, world: Affine, silhouette: Bool = false, into surface: Surface) {
        let m = simd_float4x4(columns:(SIMD4(Float(world.a),Float(world.b),0,0),
                                      SIMD4(Float(world.c),Float(world.d),0,0), SIMD4(0,0,1,0),
                                      SIMD4(Float(world.tx-Double(surface.origin.x)),Float(world.ty-Double(surface.origin.y)),0,1)))
        let p = paint.transform
        let texture = paint.kind == "image" ? paint.image.flatMap { textures[$0] } : nil
        var u = Uniforms(transform:m,viewportAndSize:SIMD4(Float(surface.color.width),Float(surface.color.height),Float(size.x),Float(size.y)),
                         color:SIMD4(Float(paint.color.r),Float(paint.color.g),Float(paint.color.b),Float(paint.color.a)),
                         gradientRow0:SIMD4(Float(p.a),Float(p.c),Float(p.tx),0),gradientRow1:SIMD4(Float(p.b),Float(p.d),Float(p.ty),0),
                         paintInfo:SIMD4(paint.kind == "linear" ? 1 : paint.kind == "radial" ? 2 : 0,Float(paint.stops.count),Float(paint.opacity),0))
        if let texture {
            u.paintInfo = SIMD4(paint.repeats == true ? 1 : 0,silhouette ? 1 : 0,Float(paint.opacity),0)
            surface.operations.append(.image(mesh,u,texture))
            return
        }
        var stops = paint.stops.map { GPUStop(color:SIMD4(Float($0.color.r),Float($0.color.g),Float($0.color.b),Float($0.color.a)),info:SIMD4(Float($0.position),0,0,0)) }
        if stops.isEmpty { stops = [GPUStop(color:SIMD4(1,1,1,1),info:.zero)] }
        surface.operations.append(.paint(mesh,u,stops))
    }
    private func resolve(_ source: MTLTexture, into target: MTLTexture,
                         command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        guard let resolvePipeline else { return }
        let descriptor = MTLRenderPassDescriptor()
        let attachment = descriptor.colorAttachments[0]!
        attachment.texture = target; attachment.loadAction = .dontCare; attachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor:descriptor) else {
            throw SceneError.gpu("Supersample resolve encoder creation failed")
        }
        encoder.setRenderPipelineState(resolvePipeline)
        encoder.setFragmentTexture(source,index:0)
        var factor = UInt32(rasterScale)
        encoder.setFragmentBytes(&factor,length:MemoryLayout<UInt32>.stride,index:0)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding(); stats.drawCalls += 1; stats.renderPasses += 1
    }
    private func renderNode(_ node:PreparedNode, parent:Affine, time:Double, target:Surface,
                            frame:FrameResources, command:MTLCommandBuffer, stats:inout RenderStatistics) throws {
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return }
        let fullSigma = Self.sigma(radius:node.source.blur ?? 0,scale:frame.scale)
        if fullSigma > Self.smallestSigma {
            // Heavy blurs hide fine detail, so those layers are drawn smaller to save memory and time.
            let shrink = max(1,pow(2,floor(log2(fullSigma/16)))), sigma = fullSigma/shrink, reach = Self.reach(sigma)
            let fullScale = frame.scale
            frame.scale /= shrink
            defer { frame.scale = fullScale }
            let smaller = Affine.scale(1/shrink,1/shrink)*parent
            guard let area = bounds(of:node,parent:smaller,time:time,effectScale:frame.scale)?
                .intersection(target.bounds.scaled(1/shrink).grown(reach,reach)) else { return }
            let surface = try acquire(frame,parent:target,covering:area,command:command,stats:&stats)
            try renderContents(of:node,state:state,parent:smaller,time:time,into:surface,frame:frame,command:command,stats:&stats)
            try finish(surface,frame:frame,command:command,stats:&stats)
            let blurred = try blur(surface,sigma:sigma,parent:target,frame:frame,command:command,stats:&stats)
            guard let visible = blurred.bounds.scaled(shrink).intersection(target.bounds) else { blurred.uses -= 1; return }
            let place = SIMD4(Float(Double(target.origin.x)/shrink-Double(blurred.origin.x)),Float(Double(target.origin.y)/shrink-Double(blurred.origin.y)),
                              Float(1/shrink),Float(state.opacity))
            target.operations.append(.blurred(blurred,place:place,scissor(visible,in:target)))
            return
        }
        let isolated = state.opacity < 1
        let surface = isolated ? try acquire(frame,parent:target,command:command,stats:&stats) : target
        try renderContents(of:node,state:state,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
        if isolated {
            try finish(surface,frame:frame,command:command,stats:&stats)
            target.operations.append(.composite(surface,mask:nil,alpha:Float(state.opacity)))
        }
    }
    private func renderContents(of node: PreparedNode, state: NodeState, parent: Affine, time: Double, into surface: Surface,
                                frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let world = parent*state.transform
        try castShadows(of:node,kind:"drop",parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
        func drawRole(_ role:String) {
            for item in node.draws where item.source.role == role {
                var paint = item.source.paint
                if let color = state.colors["\(role):\(item.source.paintIndex)"] { paint.color = color; paint.opacity = 1 }
                draw(item.mesh,paint:paint,size:item.source.size,world:world*item.source.transform,into:surface)
            }
        }
        drawRole("fills")
        try renderChildren(of:node,world:world,into:surface,frame:frame,command:command,stats:&stats) { child, target, stats in
            try renderNode(child,parent:world,time:time,target:target,frame:frame,command:command,stats:&stats)
        }
        try castShadows(of:node,kind:"inner",parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
        // Frame strokes remain above children and are not clipped away by clipsContent.
        drawRole("strokes")
    }

    /// Canvas area a node's artwork can cover. Drop shadows and layer blur count only when
    /// `effectScale` gives the output pixels per scene unit.
    private func bounds(of node: PreparedNode, parent: Affine, time: Double, effectScale: Double? = nil) -> Bounds? {
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return nil }
        let world = parent*state.transform
        var children: Bounds?
        for child in node.children { if let b = bounds(of:child,parent:world,time:time,effectScale:effectScale) { children = b.union(children) } }
        if !node.source.clip.isEmpty { children = node.clip.flatMap { children?.intersection($0.bounds.transformed(world)) } }
        var result = node.draws.reduce(children) { $1.mesh.bounds.transformed(world*$1.source.transform).union($0) }
        guard let scale = effectScale else { return result }
        for shadow in node.shadows where shadow.source.kind == "drop" && shadow.source.color.a > 0 {
            let reach = Self.reach(Self.sigma(radius:shadow.source.radius,scale:scale)), offset = shadow.source.offset
            guard let shape = shadow.contour?.bounds.transformed(world) ?? bounds(of:node,parent:parent,time:time) else { continue }
            result = shape.moved(Point(offset.x*scale,offset.y*scale)).grown(reach,reach).union(result)
        }
        let reach = Self.reach(Self.sigma(radius:node.source.blur ?? 0,scale:scale))
        return result?.grown(reach,reach)
    }
    /// The shape that casts a shadow. Figma treats every visible paint, layer and image pixel as
    /// opaque and leaves out shadows cast inside the layer.
    private func renderSilhouette(_ node: PreparedNode, parent: Affine, time: Double, target: Surface,
                                  frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return }
        let world = parent*state.transform
        func drawRole(_ role: String) {
            for item in node.draws where item.source.role == role {
                let paint = item.source.paint
                let alpha = state.colors["\(role):\(item.source.paintIndex)"]?.a
                    ?? paint.opacity*(paint.kind == "solid" || paint.kind == "image" ? paint.color.a : paint.stops.map(\.color.a).max() ?? 0)
                if alpha > 0 { draw(item.mesh,paint:paint.kind == "image" ? paint : Paint(),size:item.source.size,world:world*item.source.transform,silhouette:true,into:target) }
            }
        }
        drawRole("fills")
        try renderChildren(of:node,world:world,into:target,frame:frame,command:command,stats:&stats) { child, target, stats in
            try renderSilhouette(child,parent:world,time:time,target:target,frame:frame,command:command,stats:&stats)
        }
        drawRole("strokes")
    }
    private func renderChildren(of node: PreparedNode, world: Affine, into surface: Surface, frame: FrameResources, command: MTLCommandBuffer,
                                stats: inout RenderStatistics, render: (PreparedNode, Surface, inout RenderStatistics) throws -> Void) throws {
        if let clip = node.clip, !node.children.isEmpty {
            let children = try acquire(frame,parent:surface,command:command,stats:&stats)
            for child in node.children { try render(child,children,&stats) }
            try finish(children,frame:frame,command:command,stats:&stats)
            let mask = try acquire(frame,parent:surface,command:command,stats:&stats)
            draw(clip,paint:Paint(),size:node.source.size,world:world,into:mask)
            try finish(mask,frame:frame,command:command,stats:&stats)
            surface.operations.append(.composite(children,mask:mask,alpha:1))
        } else if node.source.clip.isEmpty {
            // An explicitly supplied clip that tessellates to zero area clips
            // every child. It is different from a node with no clip at all.
            for child in node.children { try render(child,surface,&stats) }
        }
    }
    private func castShadows(of node: PreparedNode, kind: String, parent: Affine, time: Double, into surface: Surface,
                             frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let shadows = node.shadows.filter { $0.source.kind == kind && $0.source.color.a > 0 }
        guard !shadows.isEmpty, let shape = bounds(of:node,parent:parent,time:time) else { return }
        let scale = frame.scale, world = parent*node.source.evaluate(at:time).transform
        func sigma(_ shadow: Shadow) -> Double { Self.sigma(radius:shadow.radius,scale:scale) }
        // Geometry this far outside the surface can still blur or move into it.
        let reach = shadows.map { Self.reach(sigma($0.source)) }.max()!
        let shiftX = shadows.map { abs($0.source.offset.x)*scale }.max()!, shiftY = shadows.map { abs($0.source.offset.y)*scale }.max()!
        let relevant = surface.bounds.grown(reach+shiftX,reach+shiftY)
        func silhouette(_ area: Bounds, _ record: (Surface, inout RenderStatistics) throws -> Void) throws -> Surface? {
            guard let area = area.grown(reach,reach).intersection(relevant) else { return nil }
            let result = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
            try record(result,&stats)
            try finish(result,frame:frame,command:command,stats:&stats)
            return result
        }
        var layer: Surface?
        if kind == "inner" || shadows.contains(where: { $0.source.contour == nil || $0.source.hiddenBehindLayer == true }) {
            layer = try silhouette(shape) { target, stats in
                try renderSilhouette(node,parent:parent,time:time,target:target,frame:frame,command:command,stats:&stats)
            }
        }
        defer { layer?.uses -= 1 }
        for shadow in shadows {
            let source = shadow.source
            let caster: Surface
            if source.contour == nil {
                guard let layer else { continue }
                caster = layer
            } else {
                guard let made = try silhouette(shadow.contour?.bounds.transformed(world) ?? shape,{ target, _ in
                    if let contour = shadow.contour { draw(contour,paint:Paint(),size:node.source.size,world:world,into:target) }
                }) else { continue }
                caster = made
            }
            caster.uses += 1
            var blurred = caster
            let sigma = sigma(source)
            if sigma > Self.smallestSigma { blurred = try blur(caster,sigma:sigma,parent:surface,frame:frame,command:command,stats:&stats) }
            if source.contour != nil { caster.uses -= 1 }
            let offset = Point(source.offset.x*scale,source.offset.y*scale)
            let mask = kind == "inner" || source.hiddenBehindLayer == true ? layer : nil
            guard let area = (kind == "inner" ? shape : blurred.bounds.moved(offset)).intersection(surface.bounds) else { blurred.uses -= 1; continue }
            mask?.uses += 1
            let o = surface.origin, c = source.color
            let u = ShadowUniforms(color:SIMD4(Float(c.r),Float(c.g),Float(c.b),Float(c.a)),
                                   offsets:SIMD4(Float(Double(o.x-blurred.origin.x)-offset.x),Float(Double(o.y-blurred.origin.y)-offset.y),
                                                 Float(o.x-(mask?.origin.x ?? 0)),Float(o.y-(mask?.origin.y ?? 0))),
                                   mode:SIMD4(kind == "inner" ? 2 : mask == nil ? 0 : 1,0,0,0))
            surface.operations.append(.shadow(blurred,mask:mask,u,scissor(area,in:surface)))
        }
    }
    /// Fitted to Figma renders at radius 10, 40 and 80. CSS and most design notes use 0.5.
    private static let blurSigmaPerRadius = 0.43
    /// Below this a blur changes nothing visible.
    private static let smallestSigma = 0.1
    private static func sigma(radius: Double, scale: Double) -> Double { radius*scale*blurSigmaPerRadius }
    /// How far a blur spreads, in output pixels.
    private static func reach(_ sigma: Double) -> Double { ceil(3*sigma)+1 }
    private func scissor(_ area: Bounds, in surface: Surface) -> MTLScissorRect {
        let x = Int(floor(area.low.x)), y = Int(floor(area.low.y))
        return MTLScissorRect(x:x-surface.origin.x,y:y-surface.origin.y,width:Int(ceil(area.high.x))-x,height:Int(ceil(area.high.y))-y)
    }
    private func acquire(_ frame: FrameResources, parent: Surface, covering area: Bounds, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        // Every supported GPU allows 16384. Checked before the conversion below, which traps on huge values.
        guard area.high.x-area.low.x <= 16_000, area.high.y-area.low.y <= 16_000, abs(area.low.x) <= 1e6, abs(area.low.y) <= 1e6 else {
            throw SceneError.gpu("A shadow or blur is too large at this render size")
        }
        let x = Int(floor(area.low.x)), y = Int(floor(area.low.y))
        // Rounded so that a moving or resizing layer keeps reusing the same textures.
        func length(_ from: Int, _ to: Double) -> Int { (Int(ceil(to))-from+63)/64*64 }
        return try acquire(frame,parent:parent,width:length(x,area.high.x),height:length(y,area.high.y),origin:SIMD2(x,y),command:command,stats:&stats)
    }
    /// Blurs a finished surface into a new one and gives up one use of the original.
    private func blur(_ source: Surface, sigma: Double, parent: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        let result = try acquire(frame,parent:parent,width:source.width,height:source.height,origin:source.origin,blurTarget:true,command:command,stats:&stats)
        blur(sigma:Float(sigma)).encode(commandBuffer:command,sourceTexture:source.color,destinationTexture:result.color)
        source.uses -= 1
        return result
    }
    private func blur(sigma: Float) -> MPSImageGaussianBlur {
        if let cached = blurs[sigma] { return cached }
        let blur = MPSImageGaussianBlur(device:device,sigma:sigma)
        blur.edgeMode = .zero
        // A view being resized asks for a new size every frame.
        if blurs.count >= 64 { blurs.removeAll() }
        blurs[sigma] = blur
        return blur
    }

    /// Aspect-fit rendering into a BGRA8 target. Explicit time makes seeking and tests deterministic.
    /// `present` is used by MTKView; omit for offscreen testing. Wait mode reports GPU failures.
    @discardableResult
    public func render(to texture: MTLTexture, time: Double, present: MTLDrawable? = nil,
                       waitUntilCompleted: Bool = false) throws -> MTLCommandBuffer {
        let level = requiredRefinement(for:texture)
        if level > refinement { install(try? Self.prepare(scene,device:device,tolerance:tolerance(at:level)),level:level) }
        return try renderFrame(to:texture,time:time,present:present,waitUntilCompleted:waitUntilCompleted)
    }
    @discardableResult
    func renderFrame(to texture: MTLTexture, time: Double, present: MTLDrawable? = nil,
                             waitUntilCompleted: Bool = false) throws -> MTLCommandBuffer {
        guard texture.device.registryID == device.registryID,
              texture.textureType == .type2D, texture.pixelFormat == .bgra8Unorm, texture.sampleCount == 1,
              texture.usage.isEmpty || texture.usage.contains(.renderTarget),
              texture.width > 0, texture.height > 0 else {
            throw SceneError.invalid("Expected a BGRA8 single-sample 2D render target on this Metal device, up to 16 megapixels and 8192 on one axis")
        }
        let raster = try rasterSize(width:texture.width,height:texture.height)
        let scale = min(Double(raster.width)/scene.width,Double(raster.height)/scene.height)
        let rootBytes = raster.width*raster.height*4*(sampleCount == 1 || transientSamples ? 1 : sampleCount+1)
        let outputBytes = rasterScale == 1 ? 0 : texture.width*texture.height*4
        guard rootBytes+outputBytes <= surfaceBudget else { throw SceneError.gpu("Offscreen surface budget exceeded") }
        let frame = slots[nextSlot]
        frame.semaphore.wait()
        var submitted = false
        defer { if !submitted { frame.semaphore.signal() } }
        if frame.width != texture.width || frame.height != texture.height {
            let multisample = try makeMSAA(width:raster.width,height:raster.height,storage:transientSamples ? .memoryless : .private)
            let color = rasterScale == 1 ? nil : try makeColorTarget(width:raster.width,height:raster.height)
            frame.sharedSamples = multisample; frame.rootColor = color
            frame.width = texture.width; frame.height = texture.height
            frame.surfaces.removeAll(); frame.splitSamples.removeAll(); frame.shadowSamples.removeAll()
        }
        frame.surfaceAllocations = 0; frame.scale = scale; frame.canvasBytes = raster.width*raster.height*4
        // Drop shadow sizes the previous frame no longer needed.
        frame.surfaces.removeAll { !$0.usedThisFrame && ($0.width,$0.height) != (raster.width,raster.height) }
        frame.shadowSamples = frame.shadowSamples.filter { size, _ in frame.surfaces.contains { ($0.width,$0.height) == (size.x,size.y) } }
        frame.splitSamples.removeAll { t in !frame.surfaces.contains { ($0.width,$0.height) == (t.width,t.height) } && (t.width,t.height) != (raster.width,raster.height) }
        for surface in frame.surfaces { surface.uses = 0; surface.usedThisFrame = false; surface.savedSamples = nil; surface.operations.removeAll(keepingCapacity:true) }
        let surface = Surface(color:frame.rootColor ?? texture)
        guard let command = queue.makeCommandBuffer() else { throw SceneError.gpu("Command buffer creation failed") }
        command.label = "Mettle frame \(time)"
        var stats = RenderStatistics(); stats.vertices = vertexCount
        let base = Affine.translation((Double(raster.width)-scene.width*scale)/2,(Double(raster.height)-scene.height*scale)/2) * .scale(scale,scale)
        try renderNode(root,parent:base,time:scene.localTime(time),target:surface,frame:frame,command:command,stats:&stats)
        // One pass that always clears, even for an empty or fully transparent scene.
        try finish(surface,frame:frame,command:command,stats:&stats)
        if rasterScale > 1 { try resolve(surface.color,into:texture,command:command,stats:&stats) }
        stats.surfaceCount = frame.surfaces.count+(rasterScale == 1 ? 1 : 2)
        stats.surfaceAllocations = frame.surfaceAllocations
        if let present { command.present(present) }
        let signal = frame.semaphore
        command.addCompletedHandler { _ in signal.signal() }
        submitted = true; nextSlot = (nextSlot+1)%slots.count; command.commit()
        if waitUntilCompleted {
            command.waitUntilCompleted()
            if let error = command.error { throw SceneError.gpu(error.localizedDescription) }
            stats.gpuMilliseconds = (command.gpuEndTime-command.gpuStartTime)*1000
        }
        lastStatistics = stats
        return command
    }

    /// Copies actual GPU-rendered BGRA pixels, including alpha. No screenshot reconstruction.
    public func pixels(width:Int,height:Int,time:Double) throws -> Data {
        let texture = try makeTarget(width:width,height:height)
        try render(to:texture,time:time,waitUntilCompleted:true)
        let row = ((width*4+255)/256)*256
        guard let buffer = device.makeBuffer(length:row*height,options:.storageModeShared),
              let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else {
            throw SceneError.gpu("Readback allocation failed")
        }
        blit.copy(from:texture,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
                  sourceSize:MTLSize(width:width,height:height,depth:1),to:buffer,destinationOffset:0,
                  destinationBytesPerRow:row,destinationBytesPerImage:row*height)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        if let error = command.error { throw SceneError.gpu(error.localizedDescription) }
        var data = Data(capacity:width*height*4)
        for y in 0..<height { data.append(buffer.contents().advanced(by:y*row).assumingMemoryBound(to:UInt8.self),count:width*4) }
        return data
    }
}
#endif
