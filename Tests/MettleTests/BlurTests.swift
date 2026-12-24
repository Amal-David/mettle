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
    /// The left half is white on a clear canvas, so alpha in the panel shows where the blurred picture ended up.
    private func frosted(panel size: Point, at: Point, radius: Double, canvas: Point, duration: Double = 0, bindings: [MettleBinding] = []) -> MettleScene {
        var panel = box(size, at: at, blur: 0); panel.id = "panel"; panel.backgroundBlur = radius; panel.bindings = bindings
        panel.draws[0].paint = Paint(color: RGBA(0,0,0,0.004))
        var half = box(Point(canvas.x/2,canvas.y), blur: 0)
        return MettleScene(width: canvas.x, height: canvas.y, duration: duration, root: Node(id: "root", children: [half,panel]))
    }
    func testAFullScreenBackgroundBlurFitsAtPhoneAndTabletSizes() throws {
        for (width, height, samples, scale) in [(1206,2622,4,1),(1206,2622,4,2),(1206,2622,1,2),(2064,2752,4,1)] {
            let canvas = Point(390,390*Double(height)/Double(width))
            let scene = frosted(panel: canvas, at: Point(), radius: 60, canvas: canvas)
            let frame = try MetalRenderer(scene: scene, sampleCount: samples, rasterScale: scale).pixels(width: width, height: height, time: 0)
            func alpha(_ x: Int) -> Int { Int(frame[(height/2*width+x)*4+3]) }
            // Symmetric around the edge, and still solid at the canvas edge: nothing outside bleeds in.
            XCTAssertEqual(alpha(width/2-1)+alpha(width/2), 256, accuracy: 6, "\(width)x\(height), samples \(samples), scale \(scale)")
            XCTAssertEqual(alpha(width/2-100)+alpha(width/2+99), 256, accuracy: 6)
            XCTAssertGreaterThan(alpha(2), 252); XCTAssertLessThan(alpha(width-3), 5)
        }
    }
    /// Overlapping panels need a second copy of the picture, which used to hold on to every faded layer painted after them.
    func testFadedLayersAroundOverlappingPanelsFitAtPhoneSize() throws {
        let canvas = Point(390,844)
        func faded(_ prefix: String, y: Double = 0) -> [Node] { (0..<20).map { i in
            var node = box(Point(40,40), at: Point(Double(i%8)*45,y+Double(i/8)*45), blur: 0); node.id = "\(prefix)\(i)"; node.opacity = 0.5; return node
        } }
        func panel(_ id: String, _ y: Double) -> Node {
            var node = frosted(panel: Point(300,200), at: Point(40,y), radius: 20, canvas: canvas).root.children[1]; node.id = id; return node
        }
        for children in [[panel("a",300),panel("b",400)]+faded("after"), [panel("a",300)]+faded("between")+faded("under",y:430)+[panel("b",400)]] {
            let scene = MettleScene(width: 390, height: 844, root: Node(id: "root", children: children))
            // Small enough to never split a pass to free memory.
            let small = try MetalRenderer(scene: scene).pixels(width: 402, height: 874, time: 0)
            for samples in [4,1] {
                let renderer = try MetalRenderer(scene: scene, sampleCount: samples, rasterScale: 2)
                let frame = try renderer.pixels(width: 1206, height: 2622, time: 0)
                for i in 0..<20 { // Every faded box shows once, at half strength.
                    let x = Int((Double(i%8)*45+20)*1206/390), y = Int((Double(i/8)*45+20)*1206/390)+6
                    XCTAssertEqual(Int(frame[(y*1206+x)*4+3]), 128, accuracy: 1, "box \(i), samples \(samples)")
                }
                for x in stride(from: 50, to: 340, by: 15) { for y in [410,450,475,520,590] { // Inside the later panel.
                    let sx = Int(Double(x)*402/390), sy = Int(Double(y)*402/390)
                    XCTAssertEqual(Int(frame[((sy*3+1)*1206+sx*3+1)*4+3]), Int(small[(sy*402+sx)*4+3]), accuracy: 3, "\(x),\(y), samples \(samples)")
                } }
            }
        }
    }
    /// Metal validation, on by default when running from Xcode, used to stop the app here instead.
    func testRunningOutOfMemoryAfterABlurThrows() throws {
        let deep = (0..<20).reduce(box(Point(64,64), blur: 0)) { inner, i in Node(id: "n\(i)", opacity: 0.9, children: [inner]) }
        var first = box(Point(16,16), blur: 6); first.id = "blurred"
        let renderer = try MetalRenderer(scene: MettleScene(width: 64, height: 64, root: Node(id: "root", children: [first,deep])), rasterScale: 2)
        XCTAssertThrowsError(try renderer.pixels(width: 2000, height: 2000, time: 0))
        XCTAssertNoThrow(try renderer.pixels(width: 64, height: 64, time: 0))
    }
    func testAMovingFrostedPanelReusesItsTextures() throws {
        let slide = MettleBinding("translationX", base: [0], tracks: [Track([Keyframe(0,[0]),Keyframe(1,[16])])])
        let renderer = try MetalRenderer(scene: frosted(panel: Point(32,32), at: Point(8,16), radius: 6, canvas: Point(64,64), duration: 1, bindings: [slide]))
        let target = try renderer.makeTarget(width: 512, height: 512)
        for frame in 0..<10 {
            try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true)
            if frame >= 4 { XCTAssertEqual(renderer.lastStatistics.surfaceAllocations, 0, "frame \(frame)") }
        }
    }
}
#endif
