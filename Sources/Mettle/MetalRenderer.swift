@_exported import MettleCore
#if canImport(Metal)
import Foundation
import Metal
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
}
private struct PreparedDraw { let source: Draw; let mesh: Mesh }
private final class PreparedNode {
    let source: Node
    let draws: [PreparedDraw]
    let clip: Mesh?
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
            return Mesh(buffer:buffer,count:data.count)
        }
        var draws: [PreparedDraw] = []
        for draw in source.draws { if let mesh = try makeMesh(draw.paths) { draws.append(PreparedDraw(source:draw,mesh:mesh)) } }
        self.draws = draws
        self.clip = try makeMesh(source.clip)
        self.children = try source.children.map { try PreparedNode($0,device:device,vertices:&vertices,tolerance:tolerance) }
    }
}
private final class Surface {
    let color: MTLTexture
    var inUse = false
    /// Recorded in paint order, then encoded as one pass once every sampled surface is finished.
    var operations: [Operation] = []
    /// Samples kept in memory only when a pass had to be split to free the surfaces it samples.
    var savedSamples: MTLTexture?
    var started = false
    init(color: MTLTexture) { self.color = color }
}
private enum Operation {
    case paint(Mesh, Uniforms, [GPUStop])
    case composite(Surface, mask: Surface?, alpha: Float)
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
    /// Reusable sample storage for split passes. Not counted in the surface budget.
    var splitSamples: [MTLTexture] = []
    var width = 0
    var height = 0
    var surfaceAllocations = 0
    // Each slot owns its fence. A failed encode or an out-of-order completion
    // must never make another frame's textures available for reuse.
    let semaphore = DispatchSemaphore(value: 1)
}

/// All geometry and compositing are rendered with Metal. No CoreGraphics drawing,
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
    private let slots = [FrameResources(),FrameResources()]
    private var nextSlot = 0
    private let surfaceBudget = 256*1024*1024
    private let splitBudget = 96*1024*1024

    public init(scene: MettleScene, device: MTLDevice? = MTLCreateSystemDefaultDevice(),
                sampleCount requestedSamples: Int = 4, rasterScale: Int = 1, curveTolerance: Double = Tessellator.renderTolerance) throws {
        try SceneDocument(scenes:[scene]).validate()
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
    private func makeColorTarget(width: Int, height: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
        d.usage = [.renderTarget,.shaderRead]; d.storageMode = .private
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
    private func acquire(_ frame: FrameResources, parent: Surface, command: MTLCommandBuffer, stats: inout RenderStatistics) throws -> Surface {
        func free() -> Surface? { frame.surfaces.first { !$0.inUse } }
        let width = parent.color.width, height = parent.color.height, bytes = width*height*4
        if free() == nil, (frame.surfaces.count+1)*bytes > splitBudget,
           parent.operations.contains(where: { if case .composite = $0 { return true }; return false }) {
            if sampleCount > 1, parent.savedSamples == nil {
                if let pooled = frame.splitSamples.popLast() { parent.savedSamples = pooled }
                else { parent.savedSamples = try makeMSAA(width:width,height:height,storage:.private); frame.surfaceAllocations += 1 }
            }
            try encode(parent,multisample:parent.savedSamples,last:false,command:command,stats:&stats)
        }
        if let s = free() { s.inUse = true; s.started = false; return s }
        let outputBytes = rasterScale == 1 ? 0 : frame.width*frame.height*4
        guard (frame.surfaces.count+2)*bytes+outputBytes <= surfaceBudget else {
            throw SceneError.gpu("Offscreen surface budget exceeded. Reduce render size or nested isolation/clips.")
        }
        let s = Surface(color:try makeColorTarget(width:width,height:height))
        s.inUse = true; frame.surfaces.append(s); frame.surfaceAllocations += 1; return s
    }
    private func finish(_ surface: Surface, frame: FrameResources, command: MTLCommandBuffer, stats: inout RenderStatistics) throws {
        try encode(surface,multisample:surface.savedSamples ?? frame.sharedSamples,last:true,command:command,stats:&stats)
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
            case .composite(let source, let mask, let alpha):
                e.setRenderPipelineState(compositePipeline)
                e.setFragmentTexture(source.color,index:0); e.setFragmentTexture(mask?.color ?? source.color,index:1)
                var options = SIMD4<Float>(alpha,mask == nil ? 0 : 1,0,0)
                e.setFragmentBytes(&options,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
                e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                // Sampled for the last time: later passes may overwrite it.
                source.inUse = false; mask?.inUse = false
            }
        }
        e.endEncoding(); stats.renderPasses += 1; stats.drawCalls += surface.operations.count
        surface.operations.removeAll(keepingCapacity:true)
    }
    private func draw(_ mesh: Mesh, paint: Paint, size: Point, world: Affine, into surface: Surface) {
        let m = simd_float4x4(columns:(SIMD4(Float(world.a),Float(world.b),0,0),
                                      SIMD4(Float(world.c),Float(world.d),0,0), SIMD4(0,0,1,0),
                                      SIMD4(Float(world.tx),Float(world.ty),0,1)))
        let p = paint.transform
        let u = Uniforms(transform:m,viewportAndSize:SIMD4(Float(surface.color.width),Float(surface.color.height),Float(size.x),Float(size.y)),
                         color:SIMD4(Float(paint.color.r),Float(paint.color.g),Float(paint.color.b),Float(paint.color.a)),
                         gradientRow0:SIMD4(Float(p.a),Float(p.c),Float(p.tx),0),gradientRow1:SIMD4(Float(p.b),Float(p.d),Float(p.ty),0),
                         paintInfo:SIMD4(paint.kind == "linear" ? 1 : paint.kind == "radial" ? 2 : 0,Float(paint.stops.count),Float(paint.opacity),0))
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
        let world = parent * state.transform
        let isolated = state.opacity < 1
        let surface = isolated ? try acquire(frame,parent:target,command:command,stats:&stats) : target
        func drawRole(_ role:String) {
            for item in node.draws where item.source.role == role {
                var paint = item.source.paint
                if let color = state.colors["\(role):\(item.source.paintIndex)"] { paint.color = color; paint.opacity = 1 }
                draw(item.mesh,paint:paint,size:item.source.size,world:world*item.source.transform,into:surface)
            }
        }
        drawRole("fills")
        if let clip = node.clip, !node.children.isEmpty {
            let children = try acquire(frame,parent:surface,command:command,stats:&stats)
            for child in node.children { try renderNode(child,parent:world,time:time,target:children,frame:frame,command:command,stats:&stats) }
            try finish(children,frame:frame,command:command,stats:&stats)
            let mask = try acquire(frame,parent:surface,command:command,stats:&stats)
            draw(clip,paint:Paint(),size:node.source.size,world:world,into:mask)
            try finish(mask,frame:frame,command:command,stats:&stats)
            surface.operations.append(.composite(children,mask:mask,alpha:1))
        } else if node.source.clip.isEmpty {
            // An explicitly supplied clip that tessellates to zero area clips
            // every child. It is different from a node with no clip at all.
            for child in node.children { try renderNode(child,parent:world,time:time,target:surface,frame:frame,command:command,stats:&stats) }
        }
        // Frame strokes remain above children and are not clipped away by clipsContent.
        drawRole("strokes")
        if isolated {
            try finish(surface,frame:frame,command:command,stats:&stats)
            target.operations.append(.composite(surface,mask:nil,alpha:Float(state.opacity)))
        }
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
            frame.surfaces.removeAll(); frame.splitSamples.removeAll()
        }
        frame.surfaceAllocations = 0
        for surface in frame.surfaces { surface.inUse = false; surface.savedSamples = nil; surface.operations.removeAll(keepingCapacity:true) }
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
