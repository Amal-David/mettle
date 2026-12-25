#if canImport(SwiftUI) && canImport(MetalKit)
import SwiftUI
import MetalKit
import QuartzCore

/// Native SwiftUI host for a renderer you own. Pass a fixed `time` to seek/scrub, or nil for
/// clock-driven playback. Drawing stops when a play-once scene ends; give the view a new `.id` to replay.
/// Reduced Motion shows one still frame and inactive scene phases pause playback.
/// Own accessibility/navigation in SwiftUI.
public struct MettleView {
    public let renderer: MetalRenderer
    public var time: Double?
    public var isPlaying: Bool
    public var speed: Double
    /// Frame shown under Reduce Motion. Nil uses the end of a play-once scene and the start of a repeating one.
    public var reducedMotionTime: Double?
    public var preferredFramesPerSecond: Int
    public var onComplete: () -> Void
    public var onError: (Error) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    public init(renderer: MetalRenderer, time: Double? = nil, isPlaying: Bool = true, speed: Double = 1,
                reducedMotionTime: Double? = nil, preferredFramesPerSecond: Int = 60,
                onComplete: @escaping () -> Void = {},
                onError: @escaping (Error) -> Void = { error in NSLog("Mettle: %@",String(describing:error)) }) {
        self.renderer = renderer; self.time = time; self.isPlaying = isPlaying
        self.speed = speed; self.reducedMotionTime = reducedMotionTime
        self.preferredFramesPerSecond = preferredFramesPerSecond; self.onComplete = onComplete; self.onError = onError
    }
    public final class Coordinator: NSObject, MTKViewDelegate {
        var renderer: MetalRenderer
        var elapsed = 0.0
        var lastHostTime: Double?
        var controlledTime: Double?
        private var requestedTime: Double?
        var running = false
        var speed = 1.0
        var reducedMotionTime: Double?
        var onComplete: () -> Void = {}
        private var hasBeenActive = false
        private var completed = false
        private var notified = false
        var onError: (Error)->Void
        init(_ renderer:MetalRenderer,onError:@escaping(Error)->Void) { self.renderer = renderer; self.onError = onError }
        /// Keep the user's seek position separate from Reduced Motion's display
        /// override, and never carry a previous scene's seek into a new renderer.
        func updatePlayback(renderer nextRenderer: MetalRenderer, time: Double?, isPlaying: Bool,
                            reduceMotion: Bool, sceneIsActive: Bool) {
            if renderer !== nextRenderer {
                renderer = nextRenderer; elapsed = 0; lastHostTime = nil; completed = false; notified = false
            } else if let previous = requestedTime, time == nil {
                elapsed = previous.isFinite ? max(0, previous) : 0; lastHostTime = nil; completed = false; notified = false
            }
            requestedTime = time
            let scene = renderer.scene
            let stillTime = reducedMotionTime ?? (scene.playsOnce ? scene.duration : 0)
            controlledTime = time ?? (reduceMotion ? stillTime : nil)
            // The still frame stands in for the whole run. An app may be waiting for the end,
            // and this can run inside a SwiftUI update, so report it afterwards.
            if reduceMotion, time == nil, isPlaying, scene.playsOnce, !notified {
                notified = true
                DispatchQueue.main.async { [onComplete] in onComplete() }
            }
            // UIKit and AppKit hosts can report an inactive phase forever.
            hasBeenActive = hasBeenActive || sceneIsActive
            running = isPlaying && controlledTime == nil && (sceneIsActive || !hasBeenActive)
                && (scene.playsOnce ? !completed : scene.root.hasMotion)
            if !running { lastHostTime = nil }
        }
        func advance(to now: Double) {
            guard running else { lastHostTime = nil; return }
            // A suspended app or debugger pause must not skip the animation ahead.
            if let previous = lastHostTime { elapsed += min(0.25, max(0, now-previous)) * max(0, speed) }
            lastHostTime = now
            if renderer.scene.playsOnce, elapsed >= renderer.scene.duration {
                running = false; completed = true; lastHostTime = nil
                if !notified { notified = true; onComplete() }
            }
        }
        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            // A controlled/paused view can be configured before it has a drawable.
            // Redraw after layout instead of leaving the first paused frame blank.
            // A resize can also clear a size-related render error, so resume playback.
            if running { view.isPaused = false; view.enableSetNeedsDisplay = false }
            if view.isPaused {
                DispatchQueue.main.async { [weak view] in view?.draw() }
            }
        }
        public func draw(in view: MTKView) {
            guard view.drawableSize.width > 0, view.drawableSize.height > 0, let drawable = view.currentDrawable else { return }
            let wasRunning = running
            advance(to: CACurrentMediaTime())
            if wasRunning && !running { view.isPaused = true; view.enableSetNeedsDisplay = true }
            do {
                renderer.refineInBackground(for:drawable.texture) { [weak view] in
                    if let view, view.isPaused { view.draw() } // A playing view redraws by itself.
                }
                try renderer.renderFrame(to:drawable.texture,time:controlledTime ?? elapsed,present:drawable)
            }
            catch { view.isPaused = true; onError(error) }
        }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(renderer,onError:onError) }
    private func create(context: Context) -> MTKView {
        let view = MTKView(frame:.zero,device:renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0,0,0,0)
        view.enableSetNeedsDisplay = false
        view.delegate = context.coordinator
        #if os(macOS)
        view.wantsLayer = true; view.layer?.isOpaque = false
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        #else
        view.isOpaque = false; view.backgroundColor = .clear
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        #endif
        configure(view,context:context); return view
    }
    private func configure(_ view:MTKView,context:Context) {
        let c = context.coordinator
        if view.device?.registryID != renderer.device.registryID { view.device = renderer.device }
        view.preferredFramesPerSecond = preferredFramesPerSecond
        c.speed = speed; c.reducedMotionTime = reducedMotionTime; c.onComplete = onComplete
        c.updatePlayback(renderer: renderer, time: time, isPlaying: isPlaying,
                         reduceMotion: reduceMotion, sceneIsActive: scenePhase == .active)
        c.onError = onError
        view.isPaused = !c.running
        view.enableSetNeedsDisplay = !c.running
        if view.isPaused {
            #if os(macOS)
            view.needsDisplay = true
            #else
            view.setNeedsDisplay()
            #endif
            view.draw()
        }
    }
}
#if os(macOS)
extension MettleView: NSViewRepresentable {
    public func makeNSView(context: Context) -> MTKView { create(context:context) }
    public func updateNSView(_ nsView: MTKView, context: Context) { configure(nsView,context:context) }
}
#else
extension MettleView: UIViewRepresentable {
    public func makeUIView(context: Context) -> MTKView { create(context:context) }
    public func updateUIView(_ uiView: MTKView, context: Context) { configure(uiView,context:context) }
}
#endif
#endif
