#if os(macOS)
import Metal
import XCTest
@testable import Mettle

final class MaskTests: XCTestCase {
    private func box(_ id: String, _ size: Point, at: Point = Point(), color: RGBA = RGBA(1,1,1), mask: Mask? = nil) -> Node {
        Node(id: id, transform: .translation(at.x,at.y), size: size, draws: [
            Draw(paths: [VectorPath("M0 0L\(size.x) 0L\(size.x) \(size.y)L0 \(size.y)Z")], paint: Paint(color: color), size: size)
        ], mask: mask)
    }
    func testAMaskCoversOnlyTheLayersItCounts() throws {
        for (layers, expected) in [(0,[255,255]),(1,[0,255]),(2,[0,0])] {
            let scene = MettleScene(width: 8, height: 4, root: Node(id: "root", children: [
                box("mask",Point(2,4),at: Point(3,0),mask: Mask(layers: layers)), box("left",Point(2,4)), box("right",Point(2,4),at: Point(6,0))
            ]))
            let frame = try MetalRenderer(scene: scene).pixels(width: 8, height: 4, time: 0)
            XCTAssertEqual([0,7].map { Int(frame[(8+$0)*4+3]) }, expected, "\(layers) layers")
        }
    }
    func testDocumentsWithMasksThatCannotBeDrawnAreRefused() throws {
        func document(_ children: [Node], version: Int? = nil) -> SceneDocument {
            var document = SceneDocument(scenes: [MettleScene(width: 8, height: 8, root: Node(id: "root", children: children))])
            if let version { document.version = version }
            return document
        }
        let size = Point(4,4), layer = box("layer",size)
        let good = document([box("mask",size,mask: Mask(layers: 1)),layer])
        XCTAssertEqual(good.version, 6); XCTAssertNoThrow(try good.validate())
        var frosted = box("mask",size,mask: Mask(layers: 1)); frosted.backgroundBlur = 4
        for bad in [document([box("mask",size,mask: Mask(layers: 1)),layer],version: 5),
                    document([box("mask",size,mask: Mask(layers: 2)),layer]), document([box("mask",size,mask: Mask(layers: -1)),layer]),
                    document([box("mask",size,mask: Mask(kind: "other",layers: 1)),layer]), document([frosted,layer]),
                    document([box("mask",size,mask: Mask(layers: 2)),box("inner",size,mask: Mask(layers: 1)),layer]),
                    SceneDocument(scenes: [MettleScene(width: 8, height: 8, root: box("root",size,mask: Mask(layers: 0)))])] {
            XCTAssertThrowsError(try bad.validate())
        }
    }
    func testFullScreenMasksFitAtPhoneAndTabletSizes() throws {
        for (width, height, samples, scale) in [(1206,2622,4,1),(1206,2622,4,2),(1206,2622,1,2),(2064,2752,4,1)] {
            for (kind, expected) in [("alpha",128),("vector",255),("luminance",64)] {
                let canvas = Point(390,390*Double(height)/Double(width))
                // Clips that are not plain rectangles need textures of their own.
                let clip = [VectorPath("M9 0L\(canvas.x) 0L\(canvas.x) \(canvas.y)L0 \(canvas.y)L0 9Z")]
                let scene = MettleScene(width: canvas.x, height: canvas.y, root: Node(id: "root", clip: clip, children: [
                    box("mask",canvas,color: RGBA(1,1,1,0.5),mask: Mask(kind: kind,layers: 1)), Node(id: "frame", clip: clip, children: [box("layer",canvas)])
                ]))
                let frame = try MetalRenderer(scene: scene, sampleCount: samples, rasterScale: scale).pixels(width: width, height: height, time: 0)
                XCTAssertEqual(Int(frame[(height/2*width+width/2)*4+3]), expected, accuracy: 1, "\(kind) \(width)x\(height), samples \(samples), scale \(scale)")
            }
        }
    }
    /// Figma paints everything in a vector mask black, so a luminance mask in there hides its layers.
    func testMasksInsideAVectorMaskSeeBlackShapes() throws {
        let size = Point(4,4)
        for (outer, inner, expected) in [("vector","luminance",0),("vector","alpha",255),("alpha","luminance",255)] {
            var group = Node(id: "group", children: [box("inner",size,mask: Mask(kind: inner,layers: 1)), box("shape",size)])
            group.mask = Mask(kind: outer,layers: 1)
            let scene = MettleScene(width: 4, height: 4, root: Node(id: "root", children: [group,box("layer",size)]))
            let frame = try MetalRenderer(scene: scene).pixels(width: 4, height: 4, time: 0)
            XCTAssertEqual(Int(frame[(2*4+2)*4+3]), expected, "\(inner) in \(outer)")
        }
    }
    func testAMovingMaskReusesItsTextures() throws {
        for kind in ["alpha","luminance"] {
            var mask = box("mask",Point(16,16),at: Point(8,24),mask: Mask(kind: kind,layers: 1))
            mask.bindings = [MettleBinding("translationX", base: [0], tracks: [Track([Keyframe(0,[0]),Keyframe(1,[16])])])]
            let scene = MettleScene(width: 64, height: 64, duration: 1, root: Node(id: "root", children: [mask,box("layer",Point(64,64))]))
            let renderer = try MetalRenderer(scene: scene), target = try renderer.makeTarget(width: 512, height: 512)
            for frame in 0..<10 {
                try renderer.render(to: target, time: Double(frame)/10, waitUntilCompleted: true)
                if frame >= 4 { XCTAssertEqual(renderer.lastStatistics.surfaceAllocations, 0, kind) }
            }
        }
    }
    /// A contact list: every picture has its own mask.
    func testManyMaskedLayersRenderAtPhoneSize() throws {
        let cells = (0..<60).map { i in
            Node(id: "cell\(i)", transform: .translation(Double(i%4)*97,Double(i/4)*56), children: [
                box("mask\(i)",Point(40,40),mask: Mask(layers: 1)), box("photo\(i)",Point(90,54))
            ])
        }
        let scene = MettleScene(width: 390, height: 848, root: Node(id: "root", children: cells))
        let frame = try MetalRenderer(scene: scene, rasterScale: 2).pixels(width: 1206, height: 2622, time: 0)
        for i in 0..<60 {
            func alpha(_ x: Double) -> UInt8 { frame[(Int((Double(i/4)*56+20)*2622/848)*1206+Int((Double(i%4)*97+x)*1206/390))*4+3] }
            XCTAssertEqual([alpha(20),alpha(60)], [255,0], "cell \(i)")
        }
    }
}
#endif
