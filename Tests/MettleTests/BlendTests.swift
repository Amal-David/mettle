#if os(macOS)
import Metal
import XCTest
@testable import Mettle

final class BlendTests: XCTestCase {
    private func box(_ id: String, _ size: Point = Point(4,4), at: Point = Point(), color: RGBA = RGBA(1,1,1), blend: String? = nil, paintBlend: String? = nil) -> Node {
        Node(id: id, transform: .translation(at.x,at.y), size: size, draws: [
            Draw(paths: [VectorPath("M0 0L\(size.x) 0L\(size.x) \(size.y)L0 \(size.y)Z")], paint: Paint(color: color,blend: paintBlend), size: size)
        ], blend: blend)
    }
    private func middle(_ children: [Node], samples: Int = 4) throws -> [Int] {
        let scene = MettleScene(width: 4, height: 4, root: Node(id: "root", children: children))
        try SceneDocument(scenes: [scene]).validate()
        let frame = try MetalRenderer(scene: scene, sampleCount: samples).pixels(width: 4, height: 4, time: 0)
        return [2,1,0,3].map { Int(frame[(2*4+2)*4+$0]) }
    }
    func testDocumentsWithBlendsNeedVersionSevenAndAKnownMode() throws {
        for (good, bad) in [(box("a",blend: "multiply"),box("a",blend: "other")), (box("a",paintBlend: "screen"),box("a",paintBlend: "other"))] {
            var document = SceneDocument(scenes: [MettleScene(width: 8, height: 8, root: Node(id: "root", children: [good]))])
            XCTAssertEqual(document.version, 7); XCTAssertNoThrow(try document.validate())
            document.version = 6; XCTAssertThrowsError(try document.validate())
            XCTAssertThrowsError(try SceneDocument(scenes: [MettleScene(width: 8, height: 8, root: Node(id: "root", children: [bad]))]).validate())
        }
        let shadow = Shadow(color: RGBA(0,0,0), offset: Point(), radius: 1, blend: "multiply")
        XCTAssertEqual(SceneDocument(scenes: [MettleScene(width: 8, height: 8, root: Node(id: "root", shadows: [shadow]))]).version, 7)
    }
    /// Linear burn can darken more than its own cover allows, which a parent's own surface must pass on.
    func testASeeThroughLinearBurnInAFadedGroupDarkensWhatLiesBeneath() throws {
        for samples in [1,4] {
            let burn = box("burn",color: RGBA(0,0,0,0.5),blend: "linearBurn")
            let pixel = try middle([box("back",color: RGBA(0.4,0.4,0.4)), Node(id: "group", opacity: 0.5, children: [burn])], samples: samples)
            // 0.4 - 0.5 is below black; half of that over 0.4.
            for channel in pixel[0..<3] { XCTAssertEqual(channel, 51, accuracy: 1) }
            XCTAssertEqual(pixel[3], 255)
        }
    }
    func testABlendOverNothingPaintsNormally() throws {
        XCTAssertEqual(try middle([box("a",color: RGBA(0.2,0.4,0.6),blend: "multiply")]), [51,102,153,255])
    }
    /// The shape's top row of pixels is half covered. Figma mixes a shape's paints before it smooths the
    /// edge: black tinted orange shows nothing through "screen", and red beneath green never shows.
    func testLowerPaintsDoNotShowAtTheEdgeOfAShapeWithBlendedPaints() throws {
        func edge(_ role: String, _ paints: [Paint], blend: String?) throws -> [Int] {
            let shape = [VectorPath("M0 1.5L4 1.5L4 4L0 4Z")]
            let node = Node(id: "shape", size: Point(4,4), draws: paints.map { Draw(paths: shape, paint: $0, size: Point(4,4), role: role) }, blend: blend)
            let scene = MettleScene(width: 4, height: 4, root: Node(id: "root", children: [box("back",color: blend == nil ? RGBA(1,1,1) : RGBA(0.08,0.1,0.3)), node]))
            let frame = try MetalRenderer(scene: scene).pixels(width: 4, height: 4, time: 0)
            return [2,1,0].map { Int(frame[(1*4+2)*4+$0]) }
        }
        let tint = Paint(color: RGBA(1,0.6,0.2), blend: "overlay")
        for role in ["fills","strokes"] {
            for (actual, figma) in [(try edge(role,[Paint(color: RGBA(0,0,0)),tint],blend: "screen"),[20,26,76]),
                                    (try edge(role,[Paint(color: RGBA(0,0,0)),tint],blend: nil),[127,127,127]),
                                    (try edge(role,[Paint(color: RGBA(1,0,0)),Paint(color: RGBA(0,1,0),blend: "multiply")],blend: nil),[127,127,127])] {
                for (a, b) in zip(actual,figma) { XCTAssertEqual(a, b, accuracy: 1, "\(role): \(actual)") }
            }
        }
    }
    /// A screenful of blended layers, inside a rounded screen that needs textures of its own.
    func testManyBlendedLayersRenderAtDeviceSizes() throws {
        for (width, height, scale, opacity, clips) in [(1206,2622,1,0.5,true),(1206,2622,2,1,false),(2064,2752,1,0.5,true),(3840,2160,1,1,true),(3840,2160,1,0.5,false),(1206,2622,2,0.5,true)] {
            let canvas = Point(390,390*Double(height)/Double(width))
            let clip = !clips ? [] : [VectorPath("M9 0L\(canvas.x) 0L\(canvas.x) \(canvas.y)L0 \(canvas.y)L0 9Z")]
            let layers = (0..<40).map { box("layer\($0)",canvas,color: RGBA(0.98,0.98,0.98),blend: "multiply") }
            let scene = MettleScene(width: canvas.x, height: canvas.y, root: Node(id: "root", children: [
                box("back",canvas), Node(id: "card", opacity: opacity, clip: clip, children: layers)
            ]))
            let renderer = try MetalRenderer(scene: scene, rasterScale: scale)
            if scale == 2, clips {
                // Needs more textures than the memory limit allows, which must be an error and not a wrong picture.
                XCTAssertThrowsError(try renderer.pixels(width: width, height: height, time: 0)) { XCTAssertTrue("\($0)".contains("budget")) }
                continue
            }
            let frame = try renderer.pixels(width: width, height: height, time: 0)
            // 0.98 to the power 40, in 8-bit steps.
            let dark = (0..<40).reduce(255.0) { value, _ in (value*0.98).rounded() }
            XCTAssertEqual(Int(frame[(height/2*width+width/2)*4]), Int(dark*opacity+255*(1-opacity)), accuracy: 12, "\(width)x\(height), scale \(scale)")
        }
    }
    func testAMovingBlendedLayerReusesItsTextures() throws {
        var moving = box("moving",Point(16,16),at: Point(8,24),color: RGBA(1,0,0),blend: "screen")
        moving.bindings = [MettleBinding("translationX", base: [0], tracks: [Track([Keyframe(0,[0]),Keyframe(1,[16])])])]
        let scene = MettleScene(width: 64, height: 64, duration: 1, root: Node(id: "root", children: [box("back",Point(64,64)),moving]))
        let renderer = try MetalRenderer(scene: scene), target = try renderer.makeTarget(width: 512, height: 512)
        for frame in 0..<10 {
            try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true)
            if frame >= 4 { XCTAssertEqual(renderer.lastStatistics.surfaceAllocations, 0) }
        }
    }
    func testBlendedLayersShareABackdropUntilOneCoversAnother() throws {
        func render(step: Double) throws -> (passes: Int, last: Int) {
            let layers = (0..<4).map { box("layer\($0)",Point(8,8),at: Point(Double($0)*step,0),color: RGBA(0.5,0.5,0.5),blend: "multiply") }
            let renderer = try MetalRenderer(scene: MettleScene(width: 64, height: 64, root: Node(id: "root", children: [box("back",Point(64,64))]+layers)))
            let frame = try renderer.pixels(width: 64, height: 64, time: 0)
            return (renderer.lastStatistics.renderPasses,Int(frame[(4*64+Int(step*3)+1)*4]))
        }
        let apart = try render(step: 16), overlapping = try render(step: 4)
        XCTAssertEqual(apart.last, 128, accuracy: 1)
        XCTAssertEqual(overlapping.last, 64, accuracy: 1, "the last layer must see the one before it")
        XCTAssertEqual(overlapping.passes-apart.passes, 3)
    }
    /// Glass ignores glass beneath it, so a blended layer between two panels is drawn over both
    /// backdrops. Multiplying by grey must look the same as covering with half-clear black.
    func testABlendBetweenTwoFrostedPanelsUsesTheRightBackdropForEach() throws {
        func frame(_ tint: Node) throws -> Data {
            var low = box("low",Point(64,64),color: RGBA(1,1,1,0.01)), high = low
            high.id = "high"; low.backgroundBlur = 20; high.backgroundBlur = 4
            return try MetalRenderer(scene: MettleScene(width: 64, height: 64, root: Node(id: "root", children: [
                box("left",Point(32,64),color: RGBA(1,0.5,0.25)), box("right",Point(32,64),at: Point(32,0),color: RGBA(0.1,0.3,0.9)), low, tint, high
            ]))).pixels(width: 64, height: 64, time: 0)
        }
        for blur in [nil,6.0] {
            var multiply = box("tint",Point(64,64),color: RGBA(0.5,0.5,0.5),blend: "multiply"), shade = box("tint",Point(64,64),color: RGBA(0,0,0,0.5))
            multiply.blur = blur; shade.blur = blur
            let blended = try frame(multiply), covered = try frame(shade)
            for x in 0..<64 { for channel in 0..<4 { XCTAssertEqual(Int(blended[(32*64+x)*4+channel]), Int(covered[(32*64+x)*4+channel]), accuracy: 2, "x \(x)") } }
        }
    }
}
#endif
