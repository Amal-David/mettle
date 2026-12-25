#if os(macOS) && canImport(MetalKit)
import XCTest
import MetalKit
@testable import Mettle

private final class RedrawProbeView: MTKView {
    var onDraw: (() -> Void)?
    override func draw() { onDraw?() }
}

final class HostTests: XCTestCase {
    private func renderer() throws -> MetalRenderer {
        try MetalRenderer(scene: MettleScene(width: 32, height: 32, duration: 10, root: Node(id: "root")))
    }
    func testSwitchingScenesDoesNotResumeThePreviousScenesSeekPosition() throws {
        let first = try renderer(), second = try renderer()
        let coordinator = MettleView.Coordinator(first, onError: { XCTFail("\($0)") })
        coordinator.updatePlayback(renderer: first, time: 8, isPlaying: false, reduceMotion: false, sceneIsActive: true)
        coordinator.updatePlayback(renderer: second, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        XCTAssertTrue(coordinator.renderer === second)
        XCTAssertEqual(coordinator.elapsed, 0)
        XCTAssertNil(coordinator.controlledTime)
        XCTAssertNil(coordinator.lastHostTime)
        XCTAssertTrue(coordinator.running)
    }
    func testResumingTheSameSceneStartsFromItsControlledPosition() throws {
        let renderer = try self.renderer()
        let coordinator = MettleView.Coordinator(renderer, onError: { XCTFail("\($0)") })
        coordinator.updatePlayback(renderer: renderer, time: 3.25, isPlaying: false, reduceMotion: false, sceneIsActive: true)
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        XCTAssertEqual(coordinator.elapsed, 3.25)
        XCTAssertTrue(coordinator.running)
        XCTAssertNil(coordinator.lastHostTime)
    }
    func testReducedMotionDoesNotEraseThePlaybackPositionOnResume() throws {
        let renderer = try self.renderer()
        let coordinator = MettleView.Coordinator(renderer, onError: { XCTFail("\($0)") })
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        coordinator.elapsed = 3.25; coordinator.lastHostTime = 100
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: true, sceneIsActive: true)
        XCTAssertFalse(coordinator.running)
        XCTAssertEqual(coordinator.controlledTime, 10, "Shows the state a play-once scene settles in")
        XCTAssertNil(coordinator.lastHostTime)
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        XCTAssertEqual(coordinator.elapsed, 3.25)
        XCTAssertNil(coordinator.controlledTime)
        XCTAssertTrue(coordinator.running)
    }
    func testInactiveSceneDoesNotAccumulateAClockGap() throws {
        let renderer = try self.renderer()
        let coordinator = MettleView.Coordinator(renderer, onError: { XCTFail("\($0)") })
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        coordinator.elapsed = 2; coordinator.lastHostTime = 100
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: false)
        XCTAssertFalse(coordinator.running); XCTAssertNil(coordinator.lastHostTime)
        coordinator.updatePlayback(renderer: renderer, time: nil, isPlaying: true, reduceMotion: false, sceneIsActive: true)
        XCTAssertEqual(coordinator.elapsed, 2); XCTAssertNil(coordinator.lastHostTime)
    }
    private func animated(loop: String, bindings: [MettleBinding]? = nil) throws -> MetalRenderer {
        let fade = MettleBinding("opacity", base: [1], tracks: [Track([Keyframe(0, [0]), Keyframe(2, [1])])])
        return try MetalRenderer(scene: MettleScene(width: 32, height: 32, duration: 2, loop: loop,
                                              root: Node(id: "root", bindings: bindings ?? [fade])))
    }
    private func play(_ coordinator: MettleView.Coordinator, active: Bool = true, reduceMotion: Bool = false) {
        coordinator.updatePlayback(renderer: coordinator.renderer, time: nil, isPlaying: true,
                                   reduceMotion: reduceMotion, sceneIsActive: active)
    }
    func testFinishedSceneStopsDrawingAndCompletesOnce() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "once"), onError: { XCTFail("\($0)") })
        var completions = 0; coordinator.onComplete = { completions += 1 }
        play(coordinator)
        for tick in 0...30 { coordinator.advance(to: 100 + Double(tick) * 0.1) }
        XCTAssertFalse(coordinator.running)
        play(coordinator)
        XCTAssertFalse(coordinator.running, "A parent update must not restart a finished scene")
        coordinator.advance(to: 200)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(coordinator.renderer.scene.localTime(coordinator.elapsed), 2, "The final frame stays visible")
    }
    func testRepeatingSceneNeverCompletesAndSpeedScalesTheClock() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "loop"), onError: { XCTFail("\($0)") })
        coordinator.onComplete = { XCTFail("A repeating scene has no end") }
        coordinator.speed = 2; play(coordinator)
        for tick in 0...50 { coordinator.advance(to: Double(tick) * 0.1) }
        XCTAssertTrue(coordinator.running)
        XCTAssertEqual(coordinator.elapsed, 10, accuracy: 1e-6)
    }
    func testRepeatingSceneWithoutMotionDoesNotKeepDrawing() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "loop", bindings: []), onError: { XCTFail("\($0)") })
        play(coordinator)
        XCTAssertFalse(coordinator.running)
    }
    /// An app waiting for the end, such as a splash screen, must not get stuck.
    func testReducedMotionStillReportsCompletionExactlyOnce() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "once"), onError: { XCTFail("\($0)") })
        var completions = 0; coordinator.onComplete = { completions += 1 }
        play(coordinator, reduceMotion: true); play(coordinator, reduceMotion: true)
        XCTAssertEqual(completions, 0, "Must not call back during a SwiftUI update")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(completions, 1)
        play(coordinator)
        for tick in 0...30 { coordinator.advance(to: Double(tick) * 0.1) }
        XCTAssertEqual(completions, 1)
    }
    func testReducedMotionPoseIsVisibleAndNeverOverridesAnExplicitTime() throws {
        let once = MettleView.Coordinator(try animated(loop: "once"), onError: { XCTFail("\($0)") })
        play(once, reduceMotion: true)
        XCTAssertEqual(once.renderer.scene.root.evaluate(at: once.controlledTime!).opacity, 1)
        once.reducedMotionTime = 0.5; play(once, reduceMotion: true)
        XCTAssertEqual(once.controlledTime, 0.5)
        once.updatePlayback(renderer: once.renderer, time: 1.25, isPlaying: false, reduceMotion: true, sceneIsActive: true)
        XCTAssertEqual(once.controlledTime, 1.25)
    }
    /// UIKit and AppKit hosts can report an inactive scene phase forever, so only
    /// a phase that has been active before is trusted to pause playback.
    func testHostsWithoutAScenePhaseStillPlay() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "loop"), onError: { XCTFail("\($0)") })
        play(coordinator, active: false); XCTAssertTrue(coordinator.running)
        play(coordinator, active: true); play(coordinator, active: false)
        XCTAssertFalse(coordinator.running)
    }
    func testPlaybackResumesWhenAResizeClearsARenderError() throws {
        let coordinator = MettleView.Coordinator(try animated(loop: "loop"), onError: { _ in })
        play(coordinator)
        let view = MTKView(frame: .zero, device: coordinator.renderer.device)
        view.isPaused = true
        coordinator.mtkView(view, drawableSizeWillChange: CGSize(width: 32, height: 32))
        XCTAssertFalse(view.isPaused)
    }
    func testNamedAnimationReportsAMissingFileByName() {
        XCTAssertThrowsError(try MettleAnimation.url(named: "missing", in: .main)) {
            XCTAssertTrue($0.localizedDescription.contains("missing.figmetal.json"), $0.localizedDescription)
        }
    }
    func testPausedPreviewRedrawsAfterInitialDrawableResize() throws {
        let renderer = try MetalRenderer(scene: MettleScene(width: 32, height: 32, root: Node(id: "root")))
        let coordinator = MettleView.Coordinator(renderer, onError: { XCTFail("\($0)") })
        let view = RedrawProbeView(frame: .zero, device: renderer.device)
        view.isPaused = true
        // A new MTKView starts unpaused, so a slow machine can already have queued one draw.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let redraw = expectation(description: "First controlled frame is drawn after layout")
        view.onDraw = { redraw.fulfill() }
        coordinator.mtkView(view, drawableSizeWillChange: CGSize(width: 32, height: 32))
        wait(for: [redraw], timeout: 2)
    }
}
#endif
