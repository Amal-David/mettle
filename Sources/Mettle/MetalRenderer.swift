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
    let isRectangle: Bool
}
private struct PreparedDraw { let source: Draw; let mesh: Mesh }
private struct PreparedShadow { let source: Shadow; let contour: Mesh? }
private struct Bounds {
    var low: Point, high: Point
    init(low: Point, high: Point) { self.low = low; self.high = high }
    init(containing points: [Point]) {
        self = points.dropFirst().reduce(Bounds(low:points[0],high:points[0])) { $0.union(Bounds(low:$1,high:$1)) }
    }
    func contains(_ other: Bounds) -> Bool { low.x <= other.low.x && low.y <= other.low.y && high.x >= other.high.x && high.y >= other.high.y }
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
    /// By role, a rectangle that reaches past the shape's edge, for paints that blend with each other.
    let stacks: [String: Mesh]
    let shadows: [PreparedShadow]
    /// Children in paint order. Those in one run share a mask, if it has one.
    let runs: [(mask: PreparedNode?, layers: [PreparedNode])]
    /// This layer or one inside it blurs what is behind it.
    let hasBackgroundBlur: Bool
    /// Whether anything in here looks at what is painted beneath it, which needs `FrameResources.open`.
    let readsBackdrop: Bool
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
            let bounds = Bounds(containing:points)
            let isRectangle = points.count == 6 && points.allSatisfy { ($0.x == bounds.low.x || $0.x == bounds.high.x) && ($0.y == bounds.low.y || $0.y == bounds.high.y) }
            return Mesh(buffer:buffer,count:data.count,bounds:bounds,isRectangle:isRectangle)
        }
        var draws: [PreparedDraw] = []
        for draw in source.draws { if let mesh = try makeMesh(draw.paths) { draws.append(PreparedDraw(source:draw,mesh:mesh)) } }
        self.draws = draws
        self.clip = try makeMesh(source.clip)
        var stacks: [String: Mesh] = [:]
        for (role, items) in Dictionary(grouping:draws,by:\.source.role) where items.count > 1 && items.contains(where: { $0.source.paint.blend != nil })
            && items.allSatisfy({ $0.source.paths == items[0].source.paths && $0.source.transform == items[0].source.transform }) {
            let shape = items[0].mesh.bounds, wide = shape.grown(shape.high.x-shape.low.x+64,shape.high.y-shape.low.y+64)
            stacks[role] = try makeMesh([VectorPath("M\(wide.low.x) \(wide.low.y)L\(wide.high.x) \(wide.low.y)L\(wide.high.x) \(wide.high.y)L\(wide.low.x) \(wide.high.y)Z")])
        }
        self.stacks = stacks
        self.shadows = try (source.shadows ?? []).map { PreparedShadow(source:$0,contour:try makeMesh($0.contour ?? [])) }
        var runs: [(mask: PreparedNode?, layers: [PreparedNode])] = [], masked = 0
        for child in source.children {
            let node = try PreparedNode(child,device:device,vertices:&vertices,tolerance:tolerance)
            if let mask = child.mask { runs.append((node,[])); masked = mask.layers; continue }
            if masked == 0, runs.isEmpty || runs[runs.count-1].mask != nil { runs.append((nil,[])) }
            runs[runs.count-1].layers.append(node); masked = max(0,masked-1)
        }
        self.runs = runs
        self.hasBackgroundBlur = source.hasBackgroundBlur
        self.readsBackdrop = source.hasBackgroundBlur || source.hasBlend
    }
}
private final class Surface {
    var color: MTLTexture
    /// Surface pixels per canvas pixel. Less than one inside heavily blurred layers.
    var scale = 1.0
    /// Canvas pixel at this surface's top left. Shadow surfaces cover only the area they need.
    var origin = SIMD2<Int>(0,0)
    /// Pending reads, plus one while the frame is still building or using it.
    var uses = 0
    /// Recorded in paint order, then encoded as one pass once every sampled surface is finished.
    var operations: [Operation] = []
    /// Samples kept in memory only when a pass had to be split to free the surfaces it samples.
    var savedSamples: MTLTexture?
    var started = false
    /// What the first pass starts from.
    var background = MTLClearColorMake(0,0,0,0)
    /// The same painting without background blurs, kept only while a later background blur overlaps one.
    var unfrosted: Surface?
    /// Nil if drawn by render passes; otherwise a compute blur writes it.
    let blurFormat: MTLPixelFormat?
    var usedThisFrame = false
    var width: Int { color.width }
    var height: Int { color.height }
    var bytes: Int { width*height*Self.pixelBytes(blurFormat) }
    static func pixelBytes(_ format: MTLPixelFormat?) -> Int { format == .rgba16Float ? 8 : 4 }
    var bounds: Bounds { Bounds(low:Point(Double(origin.x),Double(origin.y)),high:Point(Double(origin.x+width),Double(origin.y+height))) }
    init(color: MTLTexture, blurFormat: MTLPixelFormat? = nil) { self.color = color; self.blurFormat = blurFormat }
    func record(_ operation: Operation) {
        operations.append(operation)
        guard let unfrosted else { return }
        operation.sources.forEach { $0.uses += 1 }
        unfrosted.operations.append(operation)
    }
}
private struct ShadowUniforms {
    var color: SIMD4<Float>
    /// Surface pixel to silhouette pixel, then to layer-mask pixel.
    var offsets: SIMD4<Float>
    /// 0 drop, 1 drop hidden behind its layer, 2 inner.
    var mode: SIMD4<Float>
}
private struct Placement {
    var place: SIMD4<Float>
    var axes = SIMD4<Float>()
    var area = SIMD4<Float>()
    var mode = SIMD4<Float>()
}
private struct FrostPlacement {
    var place: SIMD4<Float>
    /// Offset to the shape's pixels, then the blur's sigma.
    var shape: SIMD4<Float>
    var axes: SIMD4<Float>
    var area: SIMD4<Float>
}
/// A surface still being painted, with how it will be drawn into the one before it.
private struct OpenSurface {
    let surface: Surface
    var mask: Surface?
    /// The mask's outline and its place on the canvas.
    var clip: (bounds: Bounds, world: Affine)?
    var opacity = 1.0
    /// Set if layers inside must not blend with what lies beneath this surface.
    var isolated = false
}
private typealias Placed = (source: Surface, mask: Surface?, placement: Placement, area: MTLScissorRect)
private enum Operation {
    case paint(Mesh, Uniforms, [GPUStop])
    case image(Mesh, Uniforms, MTLTexture)
    case composite(Surface, mask: Surface?, alpha: Float)
    /// Turns a picture's brightness into coverage.
    case luminance(Surface)
    case placed(Surface, mask: Surface?, Placement, MTLScissorRect)
    /// Mixes a surface with what lies beneath it. The numbers are `fm_blend`'s options.
    case blend(Surface, beneath: Surface, Placement, SIMD4<Int32>, MTLScissorRect)
    case frost(Surface, shape: Surface, FrostPlacement, MTLScissorRect)
    case shadow(Surface, mask: Surface?, ShadowUniforms, MTLScissorRect)
    var samples: Bool { !sources.isEmpty }
    var sources: [Surface] {
        switch self {
        case .paint, .image: return []
        case .luminance(let source): return [source]
        case .composite(let source, let mask, _), .placed(let source, let mask, _, _), .shadow(let source, let mask, _, _): return [source]+(mask.map { [$0] } ?? [])
        case .frost(let blurred, let shape, _, _): return [blurred,shape]
        case .blend(let source, let beneath, _, _, _): return [source,beneath]
        }
    }
}
/// Shader source compiles once per device, not once per renderer. Pipelines are immutable
/// and thread-safe; the lock lets renderers be created on background threads.
private final class PipelineCache: @unchecked Sendable {
    /// `replace` takes how much the target loses from the shader's second output.
    enum Blend { case none, over, replace }
    struct Key: Hashable { let device: UInt64; let vertex, fragment: String; let samples: Int; let blend: Blend }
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
        c.pixelFormat = .bgra8Unorm; c.isBlendingEnabled = key.blend != .none
        let replaces = key.blend == .replace
        c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = replaces ? .oneMinusSource1Color : .oneMinusSourceAlpha
        c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = replaces ? .oneMinusSource1Alpha : .oneMinusSourceAlpha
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
    var canvasBytes: Int { raster.x*raster.y*4 }
    /// Where the scene lies in the canvas, which can leave bars at the sides.
    var canvas = Bounds(low:Point(),high:Point())
    /// Size of the root surface, which can reach past the output.
    var raster = SIMD2<Int>(0,0)
    /// Surfaces being painted now, outermost first. Background blur looks through all of them.
    var open: [OpenSurface] = []
    var frosted: [(node: PreparedNode, area: Bounds)] = []
    /// Set if what lies past the canvas edge is unknown and must not count as a backdrop.
    var backdropLimit: Bounds?
    /// Set while painting a vector mask, which ignores how transparent its paints are.
    var opaquePaints = false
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
    private let placedPipeline: MTLRenderPipelineState?
    private let frostPipeline: MTLRenderPipelineState?
    private let blendPipeline: MTLRenderPipelineState?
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
        func pipeline(_ vertex: String,_ fragment: String, samples: Int, blend: PipelineCache.Blend = .over) throws -> MTLRenderPipelineState {
            try PipelineCache.shared.pipeline(.init(device:device.registryID,vertex:vertex,fragment:fragment,samples:samples,blend:blend),on:device)
        }
        self.paintPipeline = try pipeline("fm_vertex","fm_fragment",samples:samples)
        self.compositePipeline = try pipeline("fm_fullscreen","fm_composite",samples:samples)
        self.resolvePipeline = rasterScale == 1 && !scene.root.hasBackgroundBlur && !scene.root.hasBlend ? nil : try pipeline("fm_fullscreen","fm_downsample",samples:1,blend:.none)
        self.shadowPipeline = scene.root.hasShadows ? try pipeline("fm_fullscreen","fm_shadow",samples:samples) : nil
        self.placedPipeline = scene.root.hasBlur || scene.root.hasMask || scene.root.hasBlend ? try pipeline("fm_fullscreen","fm_placed",samples:samples) : nil
        self.frostPipeline = scene.root.hasBackgroundBlur ? try pipeline("fm_fullscreen","fm_frost",samples:samples,blend:.replace) : nil
        self.blendPipeline = scene.root.hasBlend ? try pipeline("fm_fullscreen","fm_blend",samples:samples,blend:.replace) : nil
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
    private func makeColorTarget(width: Int, height: Int, blurFormat: MTLPixelFormat? = nil) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:blurFormat ?? .bgra8Unorm,width:width,height:height,mipmapped:false)
        d.usage = blurFormat != nil ? [.shaderRead,.shaderWrite] : [.renderTarget,.shaderRead]; d.storageMode = .private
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
                         blurFormat: MTLPixelFormat? = nil, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        let width = width ?? parent.width, height = height ?? parent.height, bytes = width*height*Surface.pixelBytes(blurFormat)
        func free() -> Surface? {
            frame.surfaces.first { $0.uses == 0 && $0.width == width && $0.height == height && $0.blurFormat == blurFormat }
        }
        func pooledBytes() -> Int { frame.surfaces.reduce(0) { $0+$1.bytes } }
        func claim(_ s: Surface) -> Surface {
            s.uses = 1; s.started = false; s.usedThisFrame = true; s.origin = origin ?? parent.origin; s.scale = parent.scale; s.unfrosted = nil; s.background = MTLClearColorMake(0,0,0,0); return s
        }
        if free() == nil, pooledBytes()+bytes > splitBudget {
            for held in [parent,parent.unfrosted].compactMap({ $0 }) where held.operations.contains(where: \.samples) {
                if sampleCount > 1, held.savedSamples == nil {
                    if let i = frame.splitSamples.lastIndex(where: { $0.width == held.width && $0.height == held.height }) {
                        held.savedSamples = frame.splitSamples.remove(at:i)
                    } else { held.savedSamples = try makeMSAA(width:held.width,height:held.height,storage:.private); frame.surfaceAllocations += 1 }
                }
                try encode(held,multisample:held.savedSamples,last:false,command:command,stats:&stats)
            }
        }
        if let s = free() { return claim(s) }
        let outputBytes = frame.rootColor == nil ? 0 : frame.width*frame.height*4
        let sampleBytes = transientSamples ? 0 : frame.shadowSamples.keys.reduce(0) { $0+$1.x*$1.y*4*sampleCount }
        func neededBytes() -> Int { pooledBytes()+bytes+frame.canvasBytes+outputBytes+sampleBytes }
        if neededBytes() > surfaceBudget { frame.surfaces.removeAll { $0.uses == 0 } }
        guard neededBytes() <= surfaceBudget else {
            throw SceneError.gpu("Offscreen surface budget exceeded. Reduce render size or nested isolation/clips/shadows.")
        }
        let s = Surface(color:try makeColorTarget(width:width,height:height,blurFormat:blurFormat),blurFormat:blurFormat)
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
        c.loadAction = surface.started ? .load : .clear; surface.started = true; c.clearColor = surface.background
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
            case .luminance(let source):
                e.setRenderPipelineState(compositePipeline)
                e.setFragmentTexture(source.color,index:0); e.setFragmentTexture(source.color,index:1)
                var options = SIMD4<Float>(1,0,1,0)
                e.setFragmentBytes(&options,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                source.uses -= 1
            case .placed(let source, let mask, var u, let area):
                guard let placedPipeline else { continue }
                e.setRenderPipelineState(placedPipeline)
                e.setFragmentTexture(source.color,index:0); e.setFragmentTexture(mask?.color ?? source.color,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<Placement>.stride,index:0)
                e.setScissorRect(area)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                e.setScissorRect(MTLScissorRect(x:0,y:0,width:surface.width,height:surface.height))
                source.uses -= 1; mask?.uses -= 1
            case .blend(let source, let beneath, var u, var options, let area):
                guard let blendPipeline else { continue }
                e.setRenderPipelineState(blendPipeline)
                e.setFragmentTexture(source.color,index:0); e.setFragmentTexture(beneath.color,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<Placement>.stride,index:0)
                e.setFragmentBytes(&options,length:MemoryLayout<SIMD4<Int32>>.stride,index:1)
                e.setScissorRect(area)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                e.setScissorRect(MTLScissorRect(x:0,y:0,width:surface.width,height:surface.height))
                source.uses -= 1; beneath.uses -= 1
            case .frost(let blurred, let shape, var u, let area):
                guard let frostPipeline else { continue }
                e.setRenderPipelineState(frostPipeline)
                e.setFragmentTexture(blurred.color,index:0); e.setFragmentTexture(shape.color,index:1)
                e.setFragmentBytes(&u,length:MemoryLayout<FrostPlacement>.stride,index:0)
                e.setScissorRect(area)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                e.setScissorRect(MTLScissorRect(x:0,y:0,width:surface.width,height:surface.height))
                blurred.uses -= 1; shape.uses -= 1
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
            surface.record(.image(mesh,u,texture))
            return
        }
        var stops = paint.stops.map { GPUStop(color:SIMD4(Float($0.color.r),Float($0.color.g),Float($0.color.b),Float($0.color.a)),info:SIMD4(Float($0.position),0,0,0)) }
        if stops.isEmpty { stops = [GPUStop(color:SIMD4(1,1,1,1),info:.zero)] }
        surface.record(.paint(mesh,u,stops))
    }
    private func resolve(_ source: MTLTexture, into target: MTLTexture, origin: SIMD2<Int>, area: MTLScissorRect?,
                         command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        guard let resolvePipeline else { return }
        let descriptor = MTLRenderPassDescriptor()
        let attachment = descriptor.colorAttachments[0]!
        attachment.texture = target; attachment.loadAction = area == nil ? .dontCare : .clear; attachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor:descriptor) else {
            throw SceneError.gpu("Supersample resolve encoder creation failed")
        }
        encoder.setRenderPipelineState(resolvePipeline)
        encoder.setFragmentTexture(source,index:0)
        if let area { encoder.setScissorRect(area) }
        var from = SIMD3(UInt32(rasterScale),UInt32(-origin.x),UInt32(-origin.y))
        encoder.setFragmentBytes(&from,length:MemoryLayout<SIMD3<UInt32>>.stride,index:0)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding(); stats.drawCalls += 1; stats.renderPasses += 1
    }
    private func renderNode(_ node:PreparedNode, parent:Affine, time:Double, target:Surface,
                            frame:FrameResources, command:MTLCommandBuffer, stats:inout RenderStatistics) throws {
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return }
        let fullSigma = Self.sigma(radius:node.source.blur ?? 0,scale:frame.scale)
        if fullSigma > Self.smallestSigma {
            let shrink = Self.shrink(fullSigma), sigma = fullSigma/shrink, reach = Self.reach(sigma)
            let fullScale = frame.scale
            frame.scale /= shrink
            defer { frame.scale = fullScale }
            let smaller = Affine.scale(1/shrink,1/shrink)*parent
            guard let area = bounds(of:node,parent:smaller,time:time,effectScale:frame.scale)?
                .intersection(target.bounds.scaled(1/shrink).grown(reach,reach)) else { return }
            let surface = try acquire(frame,parent:target,covering:area,command:command,stats:&stats)
            surface.scale = target.scale/shrink
            frame.open.append(OpenSurface(surface:surface,mask:nil,opacity:state.opacity,isolated:true)); defer { frame.open.removeLast() }
            try renderContents(of:node,state:state,parent:smaller,time:time,into:surface,frame:frame,command:command,stats:&stats)
            guard let visible = surface.bounds.scaled(shrink).intersection(target.bounds) else { surface.uses -= 1; return }
            try close(surface,into:target,blend:node.source.blend,frame:frame,command:command,stats:&stats) { layer, stats in
                let blurred = try blur(layer,sigma:sigma,parent:target,frame:frame,command:command,stats:&stats)
                return (blurred,nil,Placement(place:place(blurred,in:target,scale:1/shrink,opacity:state.opacity)),scissor(visible,in:target))
            }
            return
        }
        let separate = state.opacity < 1 || node.source.blend != nil
        if separate, node.readsBackdrop {
            guard let area = bounds(of:node,parent:parent,time:time,effectScale:frame.scale)?.intersection(target.bounds) else { return }
            let surface = try acquire(frame,parent:target,covering:area,command:command,stats:&stats)
            frame.open.append(OpenSurface(surface:surface,mask:nil,opacity:state.opacity,isolated:node.source.blend != nil)); defer { frame.open.removeLast() }
            try renderContents(of:node,state:state,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
            try close(surface,into:target,blend:node.source.blend,frame:frame,command:command,stats:&stats) { layer, _ in
                (layer,nil,Placement(place:place(layer,in:target,opacity:state.opacity)),scissor(area,in:target))
            }
            return
        }
        let surface = separate ? try acquire(frame,parent:target,command:command,stats:&stats) : target
        try renderContents(of:node,state:state,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
        if separate {
            try finish(surface,frame:frame,command:command,stats:&stats)
            target.record(.composite(surface,mask:nil,alpha:Float(state.opacity)))
        }
    }
    private func renderContents(of node: PreparedNode, state: NodeState, parent: Affine, time: Double, into surface: Surface,
                                frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let world = parent*state.transform
        // Figma leaves shadows hidden behind their layer out of background blur. Nothing they
        // paint lies under the layer, so they can wait until the blur has looked.
        let late: (Shadow) -> Bool = { node.hasBackgroundBlur && $0.hiddenBehindLayer == true }
        try castShadows(of:node,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats) { $0.kind == "drop" && !late($0) }
        try blurBackground(of:node,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats)
        func drawRole(_ role:String) throws {
            if frame.opaquePaints { return drawOpaque(role,of:node,state:state,world:world,into:surface,frame:frame) }
            let items = node.draws.filter { $0.source.role == role }
            func paintAll(_ target: Surface, cover: Mesh?, _ stats: inout RenderStatistics) throws {
                for item in items {
                    var paint = item.source.paint
                    if let color = state.colors["\(role):\(item.source.paintIndex)"] { paint.color = color; paint.opacity = 1 }
                    let world = world*item.source.transform
                    try blending(paint.blend,area:item.mesh.bounds.transformed(world),into:target,frame:frame,command:command,stats:&stats) {
                        draw(cover ?? item.mesh,paint:paint,size:item.source.size,world:world,into:$0)
                    }
                }
            }
            guard let cover = node.stacks[role] else { return try paintAll(surface,cover:nil,&stats) }
            let shape = items[0].mesh, place = world*items[0].source.transform
            // A rectangle over the whole canvas shows no edge, so save the textures.
            if surface.scale == 1, shape.isRectangle, place.b == 0, place.c == 0, shape.bounds.transformed(place).grown(1e-6,1e-6).contains(frame.canvas) {
                return try paintAll(surface,cover:nil,&stats)
            }
            // Figma mixes the paints first and smooths the shape's edge once. Smoothing each would let lower paints show there.
            try clipped(by:shape,world:place,into:surface,frame:frame,command:command,stats:&stats) { try paintAll($0,cover:cover,&$1) }
        }
        try drawRole("fills")
        try renderChildren(of:node,world:world,time:time,into:surface,frame:frame,command:command,stats:&stats) { child, target, stats in
            try renderNode(child,parent:world,time:time,target:target,frame:frame,command:command,stats:&stats)
        }
        try castShadows(of:node,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats) { $0.kind == "inner" }
        // Frame strokes remain above children and are not clipped away by clipsContent.
        try drawRole("strokes")
        try castShadows(of:node,parent:parent,time:time,into:surface,frame:frame,command:command,stats:&stats) { $0.kind == "drop" && late($0) }
    }
    private func blurBackground(of node: PreparedNode, parent: Affine, time: Double, into surface: Surface,
                                frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        let fullSigma = Self.sigma(radius:node.source.backgroundBlur ?? 0,scale:frame.scale)
        guard fullSigma > Self.smallestSigma,
              var visible = bounds(of:node,parent:parent,time:time)?.intersection(surface.bounds)?.intersection(frame.canvas.scaled(surface.scale)) else { return }
        let shrink = Self.shrink(fullSigma), sigma = fullSigma/shrink, scale = surface.scale/shrink
        // Figma blurs only what lies behind the layer's own rectangle, turned with the layer and cut by
        // the clips around it, as if nothing surrounded it.
        let turn = Self.turn(parent*node.source.evaluate(at:time).transform)
        let toSurface = Affine(a:turn.a,b:turn.c,c:turn.b,d:turn.d)
        guard var area = bounds(of:node,parent:turn*parent,time:time) else { return }
        var limits = frame.open.compactMap(\.clip).map { (bounds:$0.bounds,world:Affine.scale(surface.scale,surface.scale)*$0.world) }
        if let limit = frame.backdropLimit { limits.append((limit,.scale(surface.scale,surface.scale))) }
        for limit in limits {
            guard let cut = area.intersection(limit.bounds.transformed(turn*limit.world)), let seen = visible.intersection(limit.bounds.transformed(limit.world)) else { return }
            area = cut; visible = seen
        }
        let reach = Self.reach(fullSigma)
        guard let covered = area.transformed(toSurface).intersection(visible.grown(reach,reach)) else { return }
        let shape = try acquire(frame,parent:surface,covering:visible,command:command,stats:&stats)
        try renderSilhouette(node,parent:parent,time:time,target:shape,frame:frame,command:command,stats:&stats)
        try finish(shape,frame:frame,command:command,stats:&stats)
        let behind = try frame.open.compactMap { layer in try snapshot(layer.surface.unfrosted ?? layer.surface,frame:frame,command:command,stats:&stats).map { (layer,$0) } }
        let backdrop = try acquire(frame,parent:surface,covering:covered.scaled(1/shrink),command:command,stats:&stats)
        backdrop.scale = scale
        let origin = turn.apply(Point(Double(backdrop.origin.x),Double(backdrop.origin.y))), inBackdrop = area.scaled(1/shrink).moved(Point(-origin.x,-origin.y))
        let axes = SIMD4(Float(turn.a),Float(turn.c),Float(turn.b),Float(turn.d))
        let rectangle = SIMD4(Float(inBackdrop.low.x),Float(inBackdrop.low.y),Float(inBackdrop.high.x),Float(inBackdrop.high.y))
        var opacity = 1.0
        for (layer,copy) in behind {
            opacity *= layer.opacity
            layer.mask?.uses += 1
            backdrop.operations.append(.placed(copy,mask:layer.mask,Placement(place:place(copy,in:backdrop,scale:copy.scale/scale,opacity:opacity),
                axes:axes,area:rectangle,mode:SIMD4(layer.mask == nil ? 0 : 1,1,0,0)),scissor(covered.scaled(1/shrink),in:backdrop)))
        }
        try finish(backdrop,frame:frame,command:command,stats:&stats)
        let blurred = try blur(backdrop,sigma:sigma,format:.rgba16Float,parent:surface,frame:frame,command:command,stats:&stats)
        let device = visible.scaled(1/surface.scale)
        if let index = frame.frosted.firstIndex(where: { $0.node === node }) {
            let later = frame.frosted[(index+1)...]
            if later.contains(where: { $0.area.intersection(device) != nil }) {
                try keepUnfrosted(surface,frame:frame,command:command,stats:&stats)
            } else if !later.contains(where: { next in frame.frosted[..<index].contains { $0.area.intersection(next.area) != nil } }) {
                for layer in frame.open { dropUnfrosted(layer.surface,frame:frame) }
            }
        }
        // Not `record`: the copy without background blurs must not get this one.
        surface.operations.append(.frost(blurred,shape:shape,FrostPlacement(place:place(blurred,in:surface,scale:1/shrink),
            shape:SIMD4(Float(surface.origin.x-shape.origin.x),Float(surface.origin.y-shape.origin.y),Float(sigma),0),
            axes:axes,area:rectangle),scissor(visible,in:surface)))
    }
    /// Rotation that lines surface pixels up with the layer's sides, or none for a skewed layer.
    private static func turn(_ world: Affine) -> Affine {
        let width = hypot(world.a,world.b), height = hypot(world.c,world.d)
        guard width > 0, height > 0, abs(world.a*world.c+world.b*world.d) < 1e-3*width*height else { return .identity }
        return Affine(a:world.a/width,b:world.c/height,c:world.b/width,d:world.d/height)
    }
    /// Where a background blur crosses the canvas edge, Figma also blurs in what lies past it: artwork
    /// that continues there, over the root's own background. This makes room for that in the root surface.
    private func pastCanvas(_ frosted: [(node: PreparedNode, area: Bounds)], canvas: Bounds, output: (width: Int, height: Int), scale: Double,
                            time: Double) -> (low: SIMD2<Int>, high: SIMD2<Int>, background: MTLClearColor, limit: Bounds?) {
        var low = SIMD2(0,0), high = SIMD2(output.width,output.height)
        let clear = MTLClearColorMake(0,0,0,0)
        for (node,area) in frosted where area.intersection(canvas) != nil {
            // Rounded so that a moving layer keeps reusing the same textures.
            let reach = (Int(Self.reach(Self.sigma(radius:node.source.backgroundBlur ?? 0,scale:scale)))+63)/64*64
            if area.low.x < canvas.low.x-0.01 { low.x = min(low.x,Int(floor(canvas.low.x))-reach) }
            if area.low.y < canvas.low.y-0.01 { low.y = min(low.y,Int(floor(canvas.low.y))-reach) }
            if area.high.x > canvas.high.x+0.01 { high.x = max(high.x,Int(ceil(canvas.high.x))+reach) }
            if area.high.y > canvas.high.y+0.01 { high.y = max(high.y,Int(ceil(canvas.high.y))+reach) }
        }
        let plain = (low:SIMD2(0,0),high:SIMD2(output.width,output.height),background:clear,limit:Optional(canvas))
        guard low != plain.low || high != plain.high, high.x-low.x <= 16_000, high.y-low.y <= 16_000, (high.x-low.x)*(high.y-low.y) <= 16_777_216, let background = rootBackground(time:time) else { return plain }
        return (low,high,background,nil)
    }
    /// The colour a root paints everywhere, clear if it paints nothing, or nil if it is neither.
    private func rootBackground(time: Double) -> MTLClearColor? {
        let state = root.source.evaluate(at:time)
        var result = MTLClearColorMake(0,0,0,0)
        for item in root.draws where item.source.role == "fills" {
            let paint = item.source.paint, color = state.colors["fills:\(item.source.paintIndex)"] ?? RGBA(paint.color.r,paint.color.g,paint.color.b,paint.color.a*paint.opacity)
            if paint.kind == "solid", color.a == 0 { continue }
            let shape = item.mesh.bounds.transformed(state.transform*item.source.transform)
            guard paint.kind == "solid", color.a == 1, state.opacity == 1, item.mesh.isRectangle,
                  shape.grown(1e-6,1e-6).contains(Bounds(low:Point(),high:Point(scene.width,scene.height))) else { return nil }
            result = MTLClearColorMake(color.r,color.g,color.b,1)
        }
        return result
    }
    private func keepUnfrosted(_ surface: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        if surface.unfrosted != nil { return }
        let copy = try snapshot(surface,frame:frame,command:command,stats:&stats)
        let unfrosted = try acquire(frame,parent:surface,command:command,stats:&stats)
        unfrosted.operations = copy.map { [.composite($0,mask:nil,alpha:1)] } ?? []
        surface.unfrosted = unfrosted
    }
    private func dropUnfrosted(_ surface: Surface, frame: FrameResources) {
        guard let copy = surface.unfrosted else { return }
        for source in copy.operations.flatMap(\.sources) { source.uses -= 1 }
        copy.operations.removeAll(keepingCapacity:true)
        if let samples = copy.savedSamples { frame.splitSamples.append(samples); copy.savedSamples = nil }
        copy.uses -= 1; surface.unfrosted = nil
    }
    /// Has `paint` draw into `target`, or into a surface of its own that is then blended with it.
    private func blending(_ mode: String?, area: Bounds, into target: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics,
                          paint: (Surface) -> Void) throws {
        guard let mode else { return paint(target) }
        guard let area = area.intersection(target.bounds) else { return }
        let surface = try acquire(frame,parent:target,covering:area,command:command,stats:&stats)
        paint(surface)
        try close(surface,into:target,blend:mode,frame:frame,command:command,stats:&stats) { layer, _ in
            (layer,nil,Placement(place:place(layer,in:target)),scissor(area,in:target))
        }
    }
    /// Finishes a surface and draws it into the one before it, where and with what mask `draw` says.
    /// A blended layer has no mask.
    private func close(_ surface: Surface, into target: Surface, blend: String? = nil, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics,
                       draw: (Surface, inout RenderStatistics) throws -> Placed) throws {
        try finish(surface,frame:frame,command:command,stats:&stats)
        let mode = blend.flatMap(Node.blendModes.firstIndex) ?? 0
        func operation(_ layer: Placed, unfrosted: Bool) throws -> Operation {
            guard mode > 0, let beneath = try beneath(target,area:layer.area,unfrosted:unfrosted,frame:frame,command:command,stats:&stats) else {
                return .placed(layer.source,mask:layer.mask,layer.placement,layer.area)
            }
            let offset = target.origin &- beneath.origin
            return .blend(layer.source,beneath:beneath,layer.placement,SIMD4(Int32(offset.x),Int32(offset.y),Int32(mode),0),layer.area)
        }
        // A blended layer looks different over a backdrop without background blurs.
        let differs = mode > 0 && backdrop(of:target,frame:frame).contains { $0.surface.unfrosted != nil }
        guard surface.unfrosted != nil || differs else { return target.record(try operation(try draw(surface,&stats),unfrosted:false)) }
        if let unfrosted = surface.unfrosted { try finish(unfrosted,frame:frame,command:command,stats:&stats) }
        try keepUnfrosted(target,frame:frame,command:command,stats:&stats)
        let layer = try draw(surface,&stats), other: Placed
        if let unfrosted = surface.unfrosted { other = try draw(unfrosted,&stats) } else { other = layer; layer.source.uses += 1 }
        let operations = (try operation(layer,unfrosted:false),try operation(other,unfrosted:true))
        target.operations.append(operations.0)
        target.unfrosted?.operations.append(operations.1)
    }
    /// The surfaces a layer drawn into `target` blends with, outermost first.
    private func backdrop(of target: Surface, frame: FrameResources) -> ArraySlice<OpenSurface> {
        guard let last = frame.open.lastIndex(where: { $0.surface === target }) else { return [] }
        return frame.open[(frame.open[...last].lastIndex { $0.isolated } ?? 0)...last]
    }
    /// Everything painted beneath a layer that is about to be drawn into `target`, or nil if nothing.
    /// Figma blends with it at full strength: fades and masks of the layers around apply afterwards.
    private func beneath(_ target: Surface, area: MTLScissorRect, unfrosted: Bool, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface? {
        let wanted = bounds(of:area,in:target)
        let copies = try backdrop(of:target,frame:frame).compactMap { layer in
            try snapshot(unfrosted ? layer.surface.unfrosted ?? layer.surface : layer.surface,seen:wanted,frame:frame,command:command,stats:&stats)
        }
        if copies.isEmpty || copies.count == 1 && copies[0].bounds.contains(wanted) { return copies.first }
        let result = try acquire(frame,parent:target,covering:wanted,command:command,stats:&stats)
        for copy in copies {
            guard let seen = copy.bounds.intersection(result.bounds) else { copy.uses -= 1; continue }
            result.operations.append(.placed(copy,mask:nil,Placement(place:place(copy,in:result)),scissor(seen,in:result)))
        }
        try finish(result,frame:frame,command:command,stats:&stats)
        return result
    }
    /// Where each background blur falls on the canvas, in paint order. Clips that hold the whole canvas
    /// are not applied: a screen frame's own clip must not hide what lies past the canvas edge.
    private func frostedAreas(of node: PreparedNode, parent: Affine, time: Double, canvas: Bounds, clip: Bounds? = nil) -> [(node: PreparedNode, area: Bounds)] {
        guard node.hasBackgroundBlur else { return [] }
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return [] }
        let area = (node.source.backgroundBlur ?? 0) > 0 ? bounds(of:node,parent:parent,time:time) : nil
        let own = area.flatMap { clip == nil ? $0 : $0.intersection(clip!) }.map { [(node:node,area:$0)] } ?? []
        let world = parent*state.transform
        var inner = clip
        if let shape = node.clip?.bounds.transformed(world), !shape.grown(1e-6,1e-6).contains(canvas) {
            guard let cut = clip == nil ? shape : shape.intersection(clip!) else { return own }
            inner = cut
        }
        return node.runs.reduce(into:own) { areas, run in
            for child in run.layers { areas += frostedAreas(of:child,parent:world,time:time,canvas:canvas,clip:inner) }
        }
    }
    /// What `surface` shows so far, or nil if nothing. Painting continues on top of the copy.
    /// The result carries one use for the caller besides the one for `surface`. If only `seen` matters,
    /// an earlier copy will do as long as nothing has been blended there since.
    private func snapshot(_ surface: Surface, seen: Bounds? = nil, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface? {
        if !surface.started {
            if surface.operations.isEmpty { return nil }
            if case .composite(let copy, nil, 1) = surface.operations[0], surface.operations.dropFirst().allSatisfy({ operation in
                guard let seen, case .blend(_, _, _, _, let area) = operation else { return false }
                return bounds(of:area,in:surface).intersection(seen) == nil
            }) { copy.uses += 1; return copy }
        }
        let copy = try acquire(frame,parent:surface,command:command,stats:&stats)
        try finish(surface,frame:frame,command:command,stats:&stats)
        swap(&copy.color,&surface.color)
        surface.started = false; surface.background = MTLClearColorMake(0,0,0,0)
        surface.operations = [.composite(copy,mask:nil,alpha:1)]
        copy.uses += 1
        return copy
    }

    /// Canvas area a node's artwork can cover. Drop shadows and layer blur count only when
    /// `effectScale` gives the output pixels per scene unit.
    private func bounds(of node: PreparedNode, parent: Affine, time: Double, effectScale: Double? = nil) -> Bounds? {
        let state = node.source.evaluate(at:time)
        if state.opacity <= 0 { return nil }
        let world = parent*state.transform
        var children: Bounds?
        for run in node.runs {
            var limit: Bounds?
            if let mask = run.mask {
                guard let cover = bounds(of:mask,parent:world,time:time,effectScale:effectScale) else { continue }
                limit = cover
            }
            for child in run.layers {
                guard let whole = bounds(of:child,parent:world,time:time,effectScale:effectScale), let seen = limit == nil ? whole : whole.intersection(limit!) else { continue }
                children = seen.union(children)
            }
        }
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
        drawOpaque("fills",of:node,state:state,world:world,into:target,frame:frame)
        try renderChildren(of:node,world:world,time:time,into:target,frame:frame,command:command,stats:&stats) { child, target, stats in
            try renderSilhouette(child,parent:world,time:time,target:target,frame:frame,command:command,stats:&stats)
        }
        drawOpaque("strokes",of:node,state:state,world:world,into:target,frame:frame)
    }
    /// Vector masks also fill the transparent parts of pictures, as Figma does. Shadows do not.
    private func drawOpaque(_ role: String, of node: PreparedNode, state: NodeState, world: Affine, into target: Surface, frame: FrameResources) {
        for item in node.draws where item.source.role == role {
            let paint = item.source.paint
            let alpha = state.colors["\(role):\(item.source.paintIndex)"]?.a
                ?? paint.opacity*(paint.kind == "solid" || paint.kind == "image" ? paint.color.a : paint.stops.map(\.color.a).max() ?? 0)
            if alpha > 0 { draw(item.mesh,paint:paint.kind == "image" && !frame.opaquePaints ? paint : Paint(color:RGBA(0,0,0)),size:item.source.size,world:world*item.source.transform,silhouette:true,into:target) }
        }
    }
    private func renderChildren(of node: PreparedNode, world: Affine, time: Double, into surface: Surface, frame: FrameResources, command: MTLCommandBuffer,
                                stats: inout RenderStatistics, render: (PreparedNode, Surface, inout RenderStatistics) throws -> Void) throws {
        func renderRuns(_ target: Surface, _ stats: inout RenderStatistics) throws {
            for run in node.runs {
                if let mask = run.mask {
                    try renderMasked(run.layers,by:mask,world:world,time:time,into:target,frame:frame,command:command,stats:&stats,render:render)
                } else { for child in run.layers { try render(child,target,&stats) } }
            }
        }
        if let clip = node.clip, node.readsBackdrop {
            // Early only for frosted layers, as in `renderMasked`.
            try clipped(by:clip,world:world,maskFirst:node.hasBackgroundBlur,into:surface,frame:frame,command:command,stats:&stats) { try renderRuns($0,&$1) }
        } else if let clip = node.clip, !node.runs.isEmpty {
            let children = try acquire(frame,parent:surface,command:command,stats:&stats)
            try renderRuns(children,&stats)
            try finish(children,frame:frame,command:command,stats:&stats)
            let mask = try acquire(frame,parent:surface,command:command,stats:&stats)
            draw(clip,paint:Paint(),size:node.source.size,world:world,into:mask)
            try finish(mask,frame:frame,command:command,stats:&stats)
            surface.record(.composite(children,mask:mask,alpha:1))
        } else if node.source.clip.isEmpty {
            // An explicitly supplied clip that tessellates to zero area clips
            // every child. It is different from a node with no clip at all.
            try renderRuns(surface,&stats)
        }
    }
    /// Cuts what `paint` draws to a shape. Blended layers in it still see what lies beneath `surface`.
    private func clipped(by shape: Mesh, world: Affine, maskFirst: Bool = false, into surface: Surface, frame: FrameResources, command: MTLCommandBuffer,
                         stats: inout RenderStatistics, paint: (Surface, inout RenderStatistics) throws -> Void) throws {
        let shapeArea = shape.bounds.transformed(world)
        // The usual screen frame clips at the canvas edge, where the final copy cuts anyway.
        if surface === frame.open.first?.surface, shape.isRectangle, world.b == 0, world.c == 0, shapeArea.grown(1e-6,1e-6).contains(frame.canvas) {
            return try paint(surface,&stats)
        }
        guard let area = shapeArea.intersection(surface.bounds) else { return }
        func drawMask(_ stats: inout RenderStatistics) throws -> Surface {
            let mask = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
            draw(shape,paint:Paint(),size:Point(1,1),world:world,into:mask)
            try finish(mask,frame:frame,command:command,stats:&stats)
            return mask
        }
        var mask = maskFirst ? try drawMask(&stats) : nil
        let content = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
        frame.open.append(OpenSurface(surface:content,mask:mask,clip:(shape.bounds,.scale(1/surface.scale,1/surface.scale)*world))); defer { frame.open.removeLast() }
        try paint(content,&stats)
        try close(content,into:surface,frame:frame,command:command,stats:&stats) { layer, stats in
            let drawn = try mask ?? drawMask(&stats)
            mask = drawn; drawn.uses += 1
            return (layer,drawn,Placement(place:place(layer,in:surface),mode:SIMD4(1,0,0,0)),scissor(area,in:surface))
        }
        mask?.uses -= 1
    }
    private func renderMasked(_ layers: [PreparedNode], by mask: PreparedNode, world: Affine, time: Double, into surface: Surface, frame: FrameResources,
                              command: MTLCommandBuffer, stats: inout RenderStatistics, render: (PreparedNode, Surface, inout RenderStatistics) throws -> Void) throws {
        guard !layers.isEmpty, let area = bounds(of:mask,parent:world,time:time,effectScale:frame.scale)?.intersection(surface.bounds) else { return }
        func drawMask(_ stats: inout RenderStatistics) throws -> Surface {
            let cover = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
            do {
                let opaque = frame.opaquePaints
                defer { frame.opaquePaints = opaque }
                frame.opaquePaints = opaque || mask.source.mask?.kind == "vector"
                frame.open.append(OpenSurface(surface:cover,isolated:true)); defer { frame.open.removeLast() }
                try render(mask,cover,&stats)
            }
            try finish(cover,frame:frame,command:command,stats:&stats)
            guard mask.source.mask?.kind == "luminance" else { return cover }
            let brightness = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
            brightness.record(.luminance(cover))
            try finish(brightness,frame:frame,command:command,stats:&stats)
            return brightness
        }
        // Frosted layers read the mask while they are drawn. Otherwise it is drawn once the layers are
        // finished, so that it can reuse their textures.
        var cover = layers.contains(where:\.hasBackgroundBlur) ? try drawMask(&stats) : nil
        let content = try acquire(frame,parent:surface,covering:area,command:command,stats:&stats)
        frame.open.append(OpenSurface(surface:content,mask:cover)); defer { frame.open.removeLast() }
        for layer in layers { try render(layer,content,&stats) }
        try close(content,into:surface,frame:frame,command:command,stats:&stats) { layer, stats in
            let drawn = try cover ?? drawMask(&stats)
            cover = drawn; drawn.uses += 1
            return (layer,drawn,Placement(place:place(layer,in:surface),mode:SIMD4(1,0,0,0)),scissor(area,in:surface))
        }
        cover?.uses -= 1
    }
    /// Casts the shadows `chosen` picks, which must all be of one kind.
    private func castShadows(of node: PreparedNode, parent: Affine, time: Double, into surface: Surface, frame: FrameResources,
                             command: MTLCommandBuffer, stats: inout RenderStatistics, chosen: (Shadow) -> Bool) throws {
        let shadows = node.shadows.filter { chosen($0.source) && $0.source.color.a > 0 }
        guard let kind = shadows.first?.source.kind, let shape = bounds(of:node,parent:parent,time:time) else { return }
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
            try blending(source.blend,area:area,into:surface,frame:frame,command:command,stats:&stats) { surface in
                let o = surface.origin, c = source.color
                let u = ShadowUniforms(color:SIMD4(Float(c.r),Float(c.g),Float(c.b),Float(c.a)),
                                       offsets:SIMD4(Float(Double(o.x-blurred.origin.x)-offset.x),Float(Double(o.y-blurred.origin.y)-offset.y),
                                                     Float(o.x-(mask?.origin.x ?? 0)),Float(o.y-(mask?.origin.y ?? 0))),
                                       mode:SIMD4(kind == "inner" ? 2 : mask == nil ? 0 : 1,0,0,0))
                surface.record(.shadow(blurred,mask:mask,u,scissor(area,in:surface)))
            }
        }
    }
    /// Fitted to Figma renders at radius 10, 40 and 80. CSS and most design notes use 0.5.
    private static let blurSigmaPerRadius = 0.43
    /// Below this a blur changes nothing visible.
    private static let smallestSigma = 0.1
    private static func sigma(radius: Double, scale: Double) -> Double { radius*scale*blurSigmaPerRadius }
    /// How far a blur spreads, in output pixels.
    private static func reach(_ sigma: Double) -> Double { ceil(3*sigma)+1 }
    /// Heavy blurs hide fine detail, so what they blur is drawn this much smaller to save memory and time.
    private static func shrink(_ sigma: Double) -> Double { max(1,pow(2,floor(log2(sigma/16)))) }
    /// `scale` is source pixels per target pixel.
    private func place(_ source: Surface, in target: Surface, scale: Double = 1, opacity: Double = 1) -> SIMD4<Float> {
        SIMD4(Float(Double(target.origin.x)*scale-Double(source.origin.x)),Float(Double(target.origin.y)*scale-Double(source.origin.y)),Float(scale),Float(opacity))
    }
    private func bounds(of area: MTLScissorRect, in surface: Surface) -> Bounds {
        let low = Point(Double(surface.origin.x+area.x),Double(surface.origin.y+area.y))
        return Bounds(low:low,high:Point(low.x+Double(area.width),low.y+Double(area.height)))
    }
    private func scissor(_ area: Bounds, in surface: Surface? = nil) -> MTLScissorRect {
        let origin = surface?.origin ?? SIMD2(0,0)
        let x = Int(floor(area.low.x)), y = Int(floor(area.low.y))
        return MTLScissorRect(x:x-origin.x,y:y-origin.y,width:Int(ceil(area.high.x))-x,height:Int(ceil(area.high.y))-y)
    }
    private func acquire(_ frame: FrameResources, parent: Surface, covering area: Bounds, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        // Every supported GPU allows 16384. Checked before the conversion below, which traps on huge values.
        guard area.high.x-area.low.x <= 16_000, area.high.y-area.low.y <= 16_000, abs(area.low.x) <= 1e6, abs(area.low.y) <= 1e6 else {
            throw SceneError.gpu("A shadow or blur is too large at this render size")
        }
        let x = Int(floor(area.low.x)), y = Int(floor(area.low.y))
        // Rounded so that a moving or resizing layer keeps reusing the same textures. The extra pixel
        // covers any fractional position, which must not change the size.
        func length(_ size: Double) -> Int { (Int(ceil(size-1e-6))+1+63)/64*64 }
        return try acquire(frame,parent:parent,width:length(area.high.x-area.low.x),height:length(area.high.y-area.low.y),origin:SIMD2(x,y),command:command,stats:&stats)
    }
    /// Blurs a finished surface into a new one and gives up one use of the original.
    private func blur(_ source: Surface, sigma: Double, format: MTLPixelFormat = .bgra8Unorm, parent: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        let result = try acquire(frame,parent:parent,width:source.width,height:source.height,origin:source.origin,blurFormat:format,command:command,stats:&stats)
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
        let output = try rasterSize(width:texture.width,height:texture.height)
        let scale = min(Double(output.width)/scene.width,Double(output.height)/scene.height)
        let base = Affine.translation((Double(output.width)-scene.width*scale)/2,(Double(output.height)-scene.height*scale)/2) * .scale(scale,scale)
        let canvas = Bounds(low:Point(),high:Point(scene.width,scene.height)).transformed(base)
        let frosted = frostedAreas(of:root,parent:base,time:scene.localTime(time),canvas:canvas)
        let past = pastCanvas(frosted,canvas:canvas,output:output,scale:scale,time:scene.localTime(time))
        let raster = (width:past.high.x-past.low.x,height:past.high.y-past.low.y)
        let rootBytes = raster.width*raster.height*4*(sampleCount == 1 || transientSamples ? 1 : sampleCount+1)
        let copiesToOutput = resolvePipeline != nil
        let outputBytes = copiesToOutput ? texture.width*texture.height*4 : 0
        guard rootBytes+outputBytes <= surfaceBudget else { throw SceneError.gpu("Offscreen surface budget exceeded") }
        let frame = slots[nextSlot]
        frame.semaphore.wait()
        var submitted = false
        defer { if !submitted { frame.semaphore.signal() } }
        if frame.width != texture.width || frame.height != texture.height || frame.raster != SIMD2(raster.width,raster.height) {
            let multisample = try makeMSAA(width:raster.width,height:raster.height,storage:transientSamples ? .memoryless : .private)
            let color = copiesToOutput ? try makeColorTarget(width:raster.width,height:raster.height) : nil
            frame.sharedSamples = multisample; frame.rootColor = color
            frame.width = texture.width; frame.height = texture.height; frame.raster = SIMD2(raster.width,raster.height)
            frame.surfaces.removeAll(); frame.splitSamples.removeAll(); frame.shadowSamples.removeAll()
        }
        frame.surfaceAllocations = 0; frame.scale = scale;
        // Drop shadow sizes the previous frame no longer needed.
        frame.surfaces.removeAll { !$0.usedThisFrame && ($0.width,$0.height) != (raster.width,raster.height) }
        frame.shadowSamples = frame.shadowSamples.filter { size, _ in frame.surfaces.contains { ($0.width,$0.height) == (size.x,size.y) } }
        frame.splitSamples.removeAll { t in !frame.surfaces.contains { ($0.width,$0.height) == (t.width,t.height) } && (t.width,t.height) != (raster.width,raster.height) }
        for surface in frame.surfaces { surface.uses = 0; surface.usedThisFrame = false; surface.savedSamples = nil; surface.operations.removeAll(keepingCapacity:true) }
        let surface = Surface(color:frame.rootColor ?? texture)
        surface.origin = past.low; surface.background = past.background
        // Background blur swaps textures between surfaces.
        defer { if copiesToOutput { frame.rootColor = surface.color } }
        frame.open = [OpenSurface(surface:surface)]; defer { frame.open = [] }
        guard let command = queue.makeCommandBuffer() else { throw SceneError.gpu("Command buffer creation failed") }
        command.label = "Mettle frame \(time)"
        // Metal validation stops the app if a command buffer holding a blur is dropped unsent.
        defer { if !submitted { command.commit(); command.waitUntilCompleted() } }
        var stats = RenderStatistics(); stats.vertices = vertexCount
        frame.canvas = canvas; frame.backdropLimit = past.limit
        frame.frosted = frosted; defer { frame.frosted = [] }
        try renderNode(root,parent:base,time:scene.localTime(time),target:surface,frame:frame,command:command,stats:&stats)
        // One pass that always clears, even for an empty or fully transparent scene.
        try finish(surface,frame:frame,command:command,stats:&stats)
        if copiesToOutput {
            let visible = canvas.scaled(1/Double(rasterScale)).grown(-1e-6,-1e-6)
            try resolve(surface.color,into:texture,origin:surface.origin,area:root.readsBackdrop ? scissor(visible) : nil,command:command,stats:&stats)
        }
        stats.surfaceCount = frame.surfaces.count+(copiesToOutput ? 2 : 1)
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
