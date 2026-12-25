import Foundation

public struct Diagnostic: Codable, Sendable {
    public var severity: String
    public var code: String
    public var nodeID: String
    public var message: String
}
public struct VectorPath: Codable, Equatable, Sendable {
    public var data: String
    public var windingRule: String
    public init(_ data: String, windingRule: String = "NONZERO") {
        self.data = data; self.windingRule = windingRule
    }
}
public struct GradientStop: Codable, Equatable, Sendable {
    public var position: Double
    public var color: RGBA
    public init(_ position: Double, _ color: RGBA) { self.position = position; self.color = color }
}
/// An original PNG or JPEG file, stored once however many layers show it.
public struct ImageAsset: Codable, Equatable, Sendable {
    public var data: Data
    /// Pixels after applying the rotation stored in the file.
    public var width: Int
    public var height: Int
    public init(data: Data, width: Int, height: Int) { self.data = data; self.width = width; self.height = height }
}
public struct Paint: Codable, Equatable, Sendable {
    public var kind: String
    public var color: RGBA
    public var opacity: Double
    public var transform: Affine
    public var stops: [GradientStop]
    /// Key into `MettleScene.images` when `kind` is "image". `transform` then maps the layer's
    /// unit box to the picture's unit box.
    public var image: String?
    /// Repeat the picture instead of leaving the area outside it empty.
    public var repeats: Bool?
    /// One of `Node.blendModes`: how this paint mixes with everything beneath it, the layer's other
    /// paints included. Requires format version 7.
    public var blend: String?
    public init(color: RGBA = .white, kind: String = "solid", opacity: Double = 1,
                transform: Affine = .identity, stops: [GradientStop] = [], image: String? = nil, repeats: Bool? = nil, blend: String? = nil) {
        self.kind = kind; self.color = color; self.opacity = opacity
        self.transform = transform; self.stops = stops; self.image = image; self.repeats = repeats; self.blend = blend
    }
}
public struct Draw: Codable, Equatable, Sendable {
    public var paths: [VectorPath]
    public var paint: Paint
    public var transform: Affine
    public var size: Point
    /// Original paint index, NOT draw order. Used for source-bound color animation.
    public var paintIndex: Int
    public var role: String
    public init(paths: [VectorPath], paint: Paint, size: Point,
                transform: Affine = .identity, paintIndex: Int = 0, role: String = "fills") {
        self.paths = paths; self.paint = paint; self.size = size; self.transform = transform
        self.paintIndex = paintIndex; self.role = role
    }
}
public struct Shadow: Codable, Equatable, Sendable {
    /// "drop" or "inner".
    public var kind: String
    public var color: RGBA
    /// Measured along the canvas axes, whatever the layer's rotation.
    public var offset: Point
    public var radius: Double
    /// Drop shadows only: keep the shadow from showing through a translucent layer.
    public var hiddenBehindLayer: Bool?
    /// Outline after spread, in the layer's coordinates. Nil casts the layer's own shape.
    public var contour: [VectorPath]?
    /// As for `Paint`. Requires format version 7.
    public var blend: String?
    public init(kind: String = "drop", color: RGBA, offset: Point, radius: Double,
                hiddenBehindLayer: Bool? = nil, contour: [VectorPath]? = nil, blend: String? = nil) {
        self.kind = kind; self.color = color; self.offset = offset; self.radius = radius
        self.hiddenBehindLayer = hiddenBehindLayer; self.contour = contour; self.blend = blend
    }
}
/// Makes a layer a mask: it paints nothing, and hides the next `layers` siblings wherever it does not
/// cover them. "alpha" covers with the layer's finished picture, "vector" with the same picture as if
/// every paint were opaque, "luminance" with the picture's brightness.
public struct Mask: Codable, Equatable, Sendable {
    public var kind: String
    public var layers: Int
    public init(kind: String = "alpha", layers: Int) { self.kind = kind; self.layers = layers }
}
public struct Node: Codable, Sendable {
    public var id: String
    public var name: String
    public var transform: Affine
    public var size: Point
    public var opacity: Double
    public var origin: Point
    public var draws: [Draw]
    public var clip: [VectorPath]
    public var bindings: [MettleBinding]
    public var children: [Node]
    /// Painted in order, so later shadows cover earlier ones. Requires format version 3.
    public var shadows: [Shadow]?
    /// Radius that blurs everything this layer paints, its shadows included. Requires format version 5.
    public var blur: Double?
    /// Radius that blurs what is already painted behind this layer, wherever the layer paints
    /// anything. Requires format version 5.
    public var backgroundBlur: Double?
    /// Requires format version 6.
    public var mask: Mask?
    /// How the finished layer mixes with what is painted beneath it, one of `blendModes`. Nil lets
    /// paints, shadows and layers inside blend with what lies beneath this one; any mode, "normal"
    /// too, keeps them to themselves. Requires format version 7.
    public var blend: String?
    public static let blendModes = ["normal","darken","multiply","linearBurn","colorBurn","lighten","screen","linearDodge","colorDodge",
                                    "overlay","softLight","hardLight","difference","exclusion","hue","saturation","color","luminosity"]
    public init(id: String, name: String = "", transform: Affine = .identity,
                size: Point = Point(100,100), opacity: Double = 1, origin: Point = Point(),
                draws: [Draw] = [], clip: [VectorPath] = [], bindings: [MettleBinding] = [], children: [Node] = [],
                shadows: [Shadow]? = nil, blur: Double? = nil, backgroundBlur: Double? = nil, mask: Mask? = nil, blend: String? = nil) {
        self.id = id; self.name = name; self.transform = transform; self.size = size; self.opacity = opacity
        self.origin = origin; self.draws = draws; self.clip = clip; self.bindings = bindings; self.children = children; self.shadows = shadows; self.blur = blur; self.backgroundBlur = backgroundBlur; self.mask = mask; self.blend = blend
    }
}
public struct MettleScene: Codable, Sendable {
    public var name: String
    public var width: Double
    public var height: Double
    public var duration: Double
    public var loop: String
    public var root: Node
    /// Requires format version 4.
    public var images: [String: ImageAsset]?
    public init(name: String = "Scene", width: Double, height: Double, duration: Double = 0,
                loop: String = "once", root: Node, images: [String: ImageAsset]? = nil) {
        self.name = name; self.width = width; self.height = height
        self.duration = duration; self.loop = loop; self.root = root; self.images = images
    }
    public var playsOnce: Bool { loop == "once" }
    public func localTime(_ time: Double) -> Double {
        guard duration > 0, time.isFinite else { return 0 }
        let t = max(0,time)
        if loop == "loop" { return t.truncatingRemainder(dividingBy: duration) }
        if loop == "pingPong" {
            let p = t.truncatingRemainder(dividingBy: duration * 2)
            return p <= duration ? p : duration*2-p
        }
        return min(t,duration)
    }
}
public struct SceneDocument: Codable, Sendable {
    public var format: String
    public var version: Int
    public var scenes: [MettleScene]
    public var diagnostics: [Diagnostic]
    public init(scenes: [MettleScene], diagnostics: [Diagnostic] = []) {
        self.format = "figma-metal"; self.version = scenes.contains { $0.root.hasBlend } ? 7 : scenes.contains { $0.root.hasMask } ? 6 : scenes.contains { $0.root.hasBlur } ? 5 : scenes.contains { $0.images != nil } ? 4 : scenes.contains { $0.root.hasShadows } ? 3 : 2; self.scenes = scenes; self.diagnostics = diagnostics
    }
    public static func load(url: URL, allowPartial: Bool = false) throws -> SceneDocument {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard (values.fileSize ?? 0) <= 32*1024*1024 else { throw SceneError.invalid("File exceeds 32 MiB") }
        return try decode(Data(contentsOf: url), allowPartial: allowPartial)
    }
    public static func decode(_ data: Data, allowPartial: Bool = false) throws -> SceneDocument {
        guard data.count <= 32*1024*1024 else { throw SceneError.invalid("File exceeds 32 MiB") }
        if data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            throw SceneError.unsupported("Compressed archives, including dotLottie, are not Mettle scenes. Use the Mettle Figma exporter and open its .figmetal.json file.")
        }
        let document: SceneDocument
        do { document = try JSONDecoder().decode(Self.self, from: data) }
        catch {
            // Parsed a second time only to explain a failure.
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["format"] == nil, object["layers"] is [Any], object["fr"] != nil {
                throw SceneError.unsupported("This is a Lottie export, not a Mettle scene. Use Mettle — Experimental Metal Export in Figma. Lottie is not used as an intermediate format.")
            }
            throw error
        }
        try document.validate(allowPartial: allowPartial)
        return document
    }
    public func validate(allowPartial: Bool = false) throws {
        guard format == "figma-metal", (1...7).contains(version) else { throw SceneError.unsupported("Document format/version") }
        guard !scenes.isEmpty, scenes.count <= 64 else { throw SceneError.invalid("Expected 1...64 scenes") }
        if !allowPartial, let issue = diagnostics.first(where: {$0.severity == "error"}) {
            throw SceneError.unsupported("\(issue.code) at \(issue.nodeID): \(issue.message)")
        }
        for scene in scenes {
            guard scene.width.isFinite, scene.height.isFinite, scene.width > 0, scene.height > 0,
                  scene.width <= 16384, scene.height <= 16384,
                  scene.duration.isFinite, scene.duration >= 0, scene.duration <= 86400,
                  ["once", "loop", "pingPong"].contains(scene.loop) else {
                throw SceneError.invalid("Dimensions, duration, or loop mode")
            }
            let images = scene.images ?? [:]
            guard images.isEmpty || version >= 4 else { throw SceneError.invalid("Images require scene format version 4") }
            guard images.count <= 1024, images.values.allSatisfy({ (1...4096).contains($0.width) && (1...4096).contains($0.height) }),
                  images.values.reduce(0, { $0+$1.width*$1.height }) <= 64*1024*1024 else {
                throw SceneError.invalid("A scene may have up to 1024 images, 4096 pixels on a side and 64 megapixels in total")
            }
            guard scene.root.mask == nil else { throw SceneError.invalid("The root has nothing to mask") }
            var ids = Set<String>(); var count = 0
            try validateNode(scene.root, images: images, depth: 0, ids: &ids, count: &count)
        }
    }
    private func validateNode(_ node: Node, images: [String: ImageAsset], depth: Int, ids: inout Set<String>, count: inout Int) throws {
        count += 1
        guard depth <= 64, count <= 10000, ids.insert(node.id).inserted else {
            throw SceneError.invalid("Duplicate ID, excessive depth, or node count at \(node.id)")
        }
        guard node.transform.isFinite, node.size.x.isFinite, node.size.y.isFinite,
              node.size.x >= 0, node.size.y >= 0, node.opacity.isFinite,
              (0...1).contains(node.opacity), node.origin.x.isFinite, node.origin.y.isFinite else {
            throw SceneError.invalid("Node properties at \(node.id)")
        }
        for path in node.clip { try validatePath(path) }
        if let shadows = node.shadows {
            guard version >= 3 else { throw SceneError.invalid("Shadows require scene format version 3") }
            guard shadows.count <= 64 else { throw SceneError.invalid("At most 64 shadows at \(node.id)") }
            for shadow in shadows {
                guard ["drop", "inner"].contains(shadow.kind), shadow.offset.x.isFinite, shadow.offset.y.isFinite,
                      abs(shadow.offset.x) <= 16384, abs(shadow.offset.y) <= 16384,
                      shadow.radius.isFinite, (0...4096).contains(shadow.radius) else {
                    throw SceneError.invalid("Shadow at \(node.id)")
                }
                try validateColor(shadow.color)
                for path in shadow.contour ?? [] { try validatePath(path) }
            }
        }
        for blur in [node.blur,node.backgroundBlur].compactMap({ $0 }) {
            guard blur == 0 || version >= 5 else { throw SceneError.invalid("Blur requires scene format version 5") }
            guard blur.isFinite, (0...4096).contains(blur) else { throw SceneError.invalid("Blur at \(node.id)") }
        }
        for blend in [node.blend]+node.draws.map(\.paint.blend)+(node.shadows ?? []).map(\.blend) {
            guard let blend else { continue }
            guard version >= 7 else { throw SceneError.invalid("Blend modes require scene format version 7") }
            guard Node.blendModes.contains(blend) else { throw SceneError.invalid("Blend mode at \(node.id)") }
        }
        for (index,child) in node.children.enumerated() {
            guard let mask = child.mask else { continue }
            guard version >= 6 else { throw SceneError.invalid("Masks require scene format version 6") }
            guard ["alpha","vector","luminance"].contains(mask.kind), (0..<node.children.count-index).contains(mask.layers),
                  node.children[(index+1)...].prefix(mask.layers).allSatisfy({ $0.mask == nil }), !child.hasBackgroundBlur else {
                throw SceneError.invalid("Mask at \(child.id)")
            }
        }
        for draw in node.draws {
            guard draw.transform.isFinite, draw.size.x.isFinite, draw.size.y.isFinite,
                  draw.size.x >= 0, draw.size.y >= 0,
                  ["fills", "strokes"].contains(draw.role), draw.paintIndex >= 0,
                  ["solid","linear","radial","image"].contains(draw.paint.kind),
                  draw.paint.transform.isFinite, draw.paint.opacity.isFinite,
                  (0...1).contains(draw.paint.opacity), draw.paint.stops.count <= 64 else {
                throw SceneError.invalid("Draw/paint at \(node.id)")
            }
            try validateColor(draw.paint.color)
            if draw.paint.kind == "image" {
                guard let image = draw.paint.image, images[image] != nil else { throw SceneError.invalid("Missing image at \(node.id)") }
            } else if draw.paint.kind != "solid", draw.paint.stops.count < 2 { throw SceneError.invalid("Gradient needs at least 2 stops") }
            var previous = -Double.infinity
            for stop in draw.paint.stops {
                guard stop.position.isFinite, (0...1).contains(stop.position), stop.position >= previous else {
                    throw SceneError.invalid("Gradient stop order")
                }
                previous = stop.position; try validateColor(stop.color)
            }
            for path in draw.paths { try validatePath(path) }
        }
        var fields = Set<String>()
        for binding in node.bindings {
            guard fields.insert(binding.field).inserted else {
                throw SceneError.invalid("Duplicate binding for \(binding.field) at \(node.id)")
            }
            if version == 1, binding.tracks.contains(where: { ($0.timelineOffset ?? 0) != 0 }) {
                throw SceneError.invalid("Style-local timing requires scene format version 2")
            }
            try binding.validate()
            if binding.field.contains(":") {
                let components = binding.field.split(separator: ":")
                let role = String(components[0]), index = Int(components[1])!
                let targets = node.draws.filter { $0.role == role && $0.paintIndex == index }
                guard !targets.isEmpty, targets.allSatisfy({ $0.paint.kind == "solid" }) else {
                    throw SceneError.invalid("Color binding \(binding.field) requires a matching solid paint at \(node.id)")
                }
            }
        }
        for child in node.children { try validateNode(child, images: images, depth: depth+1, ids: &ids, count: &count) }
    }
    private func validateColor(_ color: RGBA) throws {
        guard [color.r,color.g,color.b,color.a].allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw SceneError.invalid("RGBA outside 0...1")
        }
    }
    private func validatePath(_ path: VectorPath) throws {
        guard ["NONZERO","EVENODD"].contains(path.windingRule), path.data.utf8.count <= 2_000_000 else {
            throw SceneError.invalid("Path winding or length")
        }
    }
}
