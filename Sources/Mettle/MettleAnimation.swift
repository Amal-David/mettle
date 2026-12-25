#if canImport(SwiftUI) && canImport(MetalKit)
import SwiftUI

/// Loads an exported `.figmetal.json` off the main thread, then plays it at the canvas's aspect ratio.
/// The renderer survives parent updates. Use `MettleView` to seek or to share a renderer you own.
public struct MettleAnimation: View {
    private let source: Result<URL, Error>
    private let speed: Double
    private let isPlaying: Bool
    private let rasterScale: Int
    private let onComplete: () -> Void
    private let onError: (Error) -> Void
    @State private var renderer: MetalRenderer?
    @State private var loadedRequest: Request?
    private struct Request: Equatable { let url: URL?; let rasterScale: Int }
    private var request: Request { Request(url: try? source.get(), rasterScale: rasterScale) }

    /// `name` omits the extension: "hero" loads `hero.figmetal.json`.
    public init(_ name: String, bundle: Bundle = .main, isPlaying: Bool = true, speed: Double = 1, rasterScale: Int = 1,
                onComplete: @escaping () -> Void = {},
                onError: @escaping (Error) -> Void = { NSLog("Mettle: %@", String(describing: $0)) }) {
        self.init(Result { try Self.url(named: name, in: bundle) }, isPlaying, speed, rasterScale, onComplete, onError)
    }
    public init(fileURL: URL, isPlaying: Bool = true, speed: Double = 1, rasterScale: Int = 1,
                onComplete: @escaping () -> Void = {},
                onError: @escaping (Error) -> Void = { NSLog("Mettle: %@", String(describing: $0)) }) {
        self.init(.success(fileURL), isPlaying, speed, rasterScale, onComplete, onError)
    }
    private init(_ source: Result<URL, Error>, _ isPlaying: Bool, _ speed: Double, _ rasterScale: Int,
                 _ onComplete: @escaping () -> Void, _ onError: @escaping (Error) -> Void) {
        self.source = source; self.isPlaying = isPlaying; self.speed = speed; self.rasterScale = rasterScale
        self.onComplete = onComplete; self.onError = onError
    }
    static func url(named name: String, in bundle: Bundle) throws -> URL {
        guard let url = bundle.url(forResource: "\(name).figmetal", withExtension: "json") else {
            throw SceneError.invalid("\(name).figmetal.json is not in \(bundle.bundlePath). Add it to the target's resources.")
        }
        return url
    }
    // Ownership moves to the main actor once; the loading task keeps no reference.
    private struct Loaded: @unchecked Sendable { let renderer: MetalRenderer }

    public var body: some View {
        ZStack {
            if let renderer {
                MettleView(renderer: renderer, isPlaying: isPlaying, speed: speed, onComplete: onComplete, onError: onError)
                    .aspectRatio(renderer.scene.width / renderer.scene.height, contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .task(id: request) {
            // SwiftUI also runs this when the view reappears, which must not restart playback.
            if loadedRequest == request { return }
            do {
                let url = try source.get(), scale = rasterScale
                let result = try await Task.detached(priority: .userInitiated) {
                    Loaded(renderer: try MetalRenderer(scene: SceneDocument.load(url: url).scenes[0], rasterScale: scale))
                }.value
                if !Task.isCancelled { renderer = result.renderer; loadedRequest = request }
            } catch { if !Task.isCancelled { onError(error) } }
        }
    }
}
#endif
