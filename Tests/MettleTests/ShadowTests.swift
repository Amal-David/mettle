#if os(macOS)
import ImageIO
import Metal
import XCTest
@testable import Mettle

final class ShadowTests: XCTestCase {
    private func shadowed(_ shadow: Shadow, paint: Paint = Paint(color: RGBA(0,0,1))) -> Node {
        Node(id: "card", transform: .translation(16,16), size: Point(16,16), draws: [
            Draw(paths: [VectorPath("M0 0L16 0L16 16L0 16Z")], paint: paint, size: Point(16,16))
        ], shadows: [shadow])
    }
    private func pixel(_ data: Data, _ x: Int, _ y: Int, width: Int = 64) -> [UInt8] { Array(data[(y*width+x)*4..<(y*width+x)*4+4]) }

    /// Compares shadows, image fills, layer blur, background blur, masks and blend modes with Figma's own renders.
    func testRendersMatchFigmaReferences() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../fixtures")
        for (name, limit) in [("shadows/shapes",0.3),("shadows/containers",0.2),("shadows/nesting",0.6),("images/placement",0.35),("images/shadows",0.1),
                              ("blur/layers",0.6),("blur/shadows",0.4),
                              ("blur/backdrop",0.35),("blur/backdrop-overlaps",0.35),("blur/backdrop-crossing",0.15),("blur/backdrop-gradient",0.6),
                              ("masks/shapes",0.4),("masks/nesting",0.4),("masks/shadows",0.5),
                              ("blend/modes",0.2),("blend/structure",0.6),("blend/nesting",0.55),("blend/masks",0.65),("blend/paints",0.65)] {
            let scene = try SceneDocument.load(url: folder.appendingPathComponent("\(name).figmetal.json")).scenes[0]
            let file = folder.appendingPathComponent("\(name).reference.png") as CFURL
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(file,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) })
            let source = try XCTUnwrap(image.dataProvider?.data as Data?), step = image.bitsPerPixel/8
            let native = try MetalRenderer(scene: scene).pixels(width: image.width, height: image.height, time: 0)
            var total = 0, far = 0
            // Raw buffers: Data subscripts take half a minute here in a debug build.
            source.withUnsafeBytes { source in native.withUnsafeBytes { native in
                for y in 0..<image.height { for x in 0..<image.width {
                    let a = y*image.bytesPerRow+x*step, b = (y*image.width+x)*4
                    let red = abs(Int(source[a])-Int(native[b+2])), green = abs(Int(source[a+1])-Int(native[b+1]))
                    let blue = abs(Int(source[a+2])-Int(native[b]))
                    total += red+green+blue; if max(red,green,blue) > 40 { far += 1 }
                } }
            } }
            let pixels = Double(image.width*image.height)
            XCTAssertLessThan(Double(total)/3/pixels, limit, "\(name) mean error, 8-bit levels")
            XCTAssertLessThan(Double(far)/pixels, 0.001, "\(name) share of clearly wrong pixels")
        }
    }
    func testRepeatedFramesReuseShadowTexturesWhileTheLayerMoves() throws {
        var card = shadowed(Shadow(color: RGBA(0,0,0,1), offset: Point(0,2), radius: 6))
        card.bindings = [MettleBinding("translationX", base: [0], tracks: [Track([Keyframe(0,[0]),Keyframe(1,[16])])])]
        let renderer = try MetalRenderer(scene: MettleScene(width: 64, height: 64, duration: 1, root: card))
        let target = try renderer.makeTarget(width: 512, height: 512)
        for frame in 0..<4 { try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true) }
        for frame in 4..<10 {
            try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true)
            XCTAssertEqual(renderer.lastStatistics.surfaceAllocations, 0)
        }
    }
    func testManyShadowsRenderAtFullScreenSizes() throws {
        let cards = (0..<20).map { i -> Node in
            var card = shadowed(Shadow(color: RGBA(0,0,0,0.3), offset: Point(0,1), radius: 4, hiddenBehindLayer: true))
            card.id = "card\(i)"; card.transform = .translation(Double(i%4)*16,Double(i/4)*28); return card
        }
        let scene = MettleScene(width: 64, height: 139, root: Node(id: "root", children: cards))
        for (width, height, scale) in [(1206,2622,2),(3840,2160,1)] {
            let renderer = try MetalRenderer(scene: scene, rasterScale: scale)
            try renderer.render(to: renderer.makeTarget(width: width, height: height), time: 0, waitUntilCompleted: true)
        }
        // Whole-pixel size, so the same spot under every card in a column must match,
        // including across the point where the root pass is split to reuse memory.
        for samples in [4,1] {
            let renderer = try MetalRenderer(scene: scene, sampleCount: samples, rasterScale: 2)
            let frame = try renderer.pixels(width: 1216, height: 2641, time: 0)
            // 20 silhouettes, the root and the final resolve would be 22.
            XCTAssertGreaterThan(renderer.lastStatistics.renderPasses, 22)
            let first = pixel(frame, 8*19, 17*19, width: 1216)
            XCTAssertGreaterThan(first[3], 10)
            for row in 1..<5 { XCTAssertEqual(pixel(frame, 8*19, (row*28+17)*19, width: 1216), first, "row \(row)") }
        }
    }
    func testWideCanvasKeepsTheWholeShadowAndImpossibleSizesThrow() throws {
        let wide = Node(id: "wide", size: Point(1024,8), draws: [
            Draw(paths: [VectorPath("M0 0L1024 0L1024 8L0 8Z")], paint: Paint(), size: Point(1024,8))
        ], shadows: [Shadow(kind: "inner", color: RGBA(1,0,0,1), offset: Point(0,0), radius: 2)])
        let frame = try MetalRenderer(scene: MettleScene(width: 1024, height: 8, root: wide)).pixels(width: 8192, height: 64, time: 0)
        for x in [10,100] { XCTAssertEqual(pixel(frame,x,32,width: 8192), pixel(frame,8191-x,32,width: 8192), "mirrored at \(x)") }
        XCTAssertEqual(pixel(frame,8091,32,width: 8192), [255,255,255,255])
        var card = shadowed(Shadow(color: .white, offset: Point(), radius: 4)); card.transform = .identity
        XCTAssertThrowsError(try MetalRenderer(scene: MettleScene(width: 1e-18, height: 1e-18, root: card)).pixels(width: 64, height: 64, time: 0))
    }
    func testAHiddenLayerCastsNoShadow() throws {
        var card = shadowed(Shadow(color: RGBA(1,0,0,1), offset: Point(24,0), radius: 0))
        let scene = { MettleScene(width: 64, height: 64, root: card) }
        XCTAssertEqual(pixel(try MetalRenderer(scene: scene()).pixels(width: 64, height: 64, time: 0),48,24), [0,0,255,255])
        card.opacity = 0
        XCTAssertEqual(pixel(try MetalRenderer(scene: scene()).pixels(width: 64, height: 64, time: 0),48,24), [0,0,0,0])
    }
}
#endif
