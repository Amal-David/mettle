import XCTest
@testable import MettleCore

final class RuntimeValidationTests: XCTestCase {
    private func draw(index: Int = 0, role: String = "fills", kind: String = "solid") -> Draw {
        Draw(paths: [VectorPath("M0 0 H10 V10 H0 Z")],
             paint: Paint(kind: kind, stops: kind == "solid" ? [] : [GradientStop(0, .white), GradientStop(1, .white)]),
             size: Point(10, 10), paintIndex: index, role: role)
    }

    private func validate(_ node: Node) throws {
        try SceneDocument(scenes: [MettleScene(width: 10, height: 10, duration: 1, root: node)]).validate()
    }

    func testDuplicateFieldsCannotSilentlyOverrideOrDoubleApplyMotion() {
        let track = Track([Keyframe(0, [0]), Keyframe(1, [10])])
        let node = Node(id: "card", bindings: [
            MettleBinding("translationX", base: [0], tracks: [track]),
            MettleBinding("translationX", base: [0], tracks: [track])
        ])
        XCTAssertThrowsError(try validate(node))
    }

    func testPaintBindingRequiresCanonicalIndex() {
        for field in ["fills:01", "fills:+1", "fills:-1", "fills:1:2", "fills:", "strokes: 1"] {
            XCTAssertThrowsError(try MettleBinding(field, base: [1, 0, 0, 1], tracks: []).validate(), field)
        }
        XCTAssertNoThrow(try MettleBinding("fills:12", base: [1, 0, 0, 1], tracks: []).validate())
    }

    func testUnknownDrawRoleAndNegativePaintIndexCannotDisappearSilently() {
        XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw(role: "fill")])))
        XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw(index: -1)])))
    }

    func testColorBindingMustReachMatchingOriginalSolidPaint() {
        let binding = MettleBinding("fills:7", base: [1, 0, 0, 1], tracks: [])
        // Original paint indices can be sparse when earlier source paints are hidden.
        XCTAssertNoThrow(try validate(Node(id: "card", draws: [draw(index: 7)], bindings: [binding])))
        XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw(index: 0)], bindings: [binding])))
        XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw(index: 7, role: "strokes")], bindings: [binding])))
        XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw(index: 7, kind: "linear")], bindings: [binding])))
    }

    func testSeveralPathsMayShareTheSameSourcePaintBinding() {
        let binding = MettleBinding("fills:7", base: [1, 0, 0, 1], tracks: [])
        XCTAssertNoThrow(try validate(Node(id: "outlined-text", draws: [draw(index: 7), draw(index: 7)], bindings: [binding])))
    }

    func testMalformedBindingIsRejectedBeforePaintLookup() {
        for field in ["fills:bad", "fills:", "fills:2:7"] {
            XCTAssertThrowsError(try validate(Node(id: "card", draws: [draw()], bindings: [
                MettleBinding(field, base: [1, 0, 0, 1], tracks: [])
            ])))
        }
    }
    func testShadowsNeedAVersionOlderPlayersRefuse() throws {
        var document = SceneDocument(scenes: [MettleScene(width: 10, height: 10, root: Node(id: "a",
            shadows: [Shadow(color: .white, offset: Point(), radius: 4)]))])
        XCTAssertNoThrow(try document.validate())
        document.version = 2
        XCTAssertThrowsError(try document.validate())
        document.version = 3; document.scenes[0].root.shadows![0].radius = -1
        XCTAssertThrowsError(try document.validate())
    }
    func testBlursNeedAVersionOlderPlayersRefuse() throws {
        for blur in [\Node.blur, \Node.backgroundBlur] {
            var layer = Node(id: "b"); layer[keyPath: blur] = 4
            var document = SceneDocument(scenes: [MettleScene(width: 10, height: 10, root: Node(id: "a", children: [layer]))])
            XCTAssertNoThrow(try document.validate())
            document.version = 4
            XCTAssertThrowsError(try document.validate())
            document.version = 5; document.scenes[0].root.children[0][keyPath: blur] = .infinity
            XCTAssertThrowsError(try document.validate())
        }
    }
}
