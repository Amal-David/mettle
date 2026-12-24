#if os(macOS)
import Metal
import XCTest
@testable import Mettle

final class BlurTests: XCTestCase {
    private func box(_ size: Point, at: Point = Point(), blur: Double) -> Node {
        Node(id: "box", transform: .translation(at.x,at.y), size: size, draws: [
            Draw(paths: [VectorPath("M0 0L\(size.x) 0L\(size.x) \(size.y)L0 \(size.y)Z")], paint: Paint(), size: size)
        ], blur: blur)
    }
    /// A backdrop larger than the screen with a strong blur used to exceed the memory budget at raster scale 2.
    func testAStrongBlurOnAnOversizedLayerFitsAndKeepsItsPlace() throws {
        let scene = MettleScene(width: 390, height: 844, root: Node(id: "root", children: [
            box(Point(265,984), at: Point(-70,-70), blur: 90)
        ]))
        for (samples, scale) in [(4,1),(4,2),(1,2)] {
            let frame = try MetalRenderer(scene: scene, sampleCount: samples, rasterScale: scale).pixels(width: 1206, height: 2622, time: 0)
            func alpha(_ x: Int) -> Int { Int(frame[(1311*1206+x)*4+3]) }
            // The box ends at the middle of the canvas, where a symmetric blur leaves half.
            XCTAssertEqual(alpha(602)+alpha(603), 255, accuracy: 6, "samples \(samples), scale \(scale)")
            XCTAssertEqual(alpha(602-150)+alpha(603+150), 255, accuracy: 6)
            // 1.9 standard deviations inside the left edge: 97.1% of 255.
            XCTAssertEqual(alpha(10), 248, accuracy: 3); XCTAssertLessThan(alpha(1195), 5)
        }
    }
    func testAMovingBlurredLayerReusesItsTextures() throws {
        var card = box(Point(16,16), at: Point(16,16), blur: 6)
        card.bindings = [MettleBinding("translationX", base: [0], tracks: [Track([Keyframe(0,[0]),Keyframe(1,[16])])])]
        let renderer = try MetalRenderer(scene: MettleScene(width: 64, height: 64, duration: 1, root: card))
        let target = try renderer.makeTarget(width: 512, height: 512)
        for frame in 0..<10 {
            try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true)
            if frame >= 4 { XCTAssertEqual(renderer.lastStatistics.surfaceAllocations, 0) }
        }
    }
}
#endif
