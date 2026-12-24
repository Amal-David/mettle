#if os(macOS)
import ImageIO
import Metal
import XCTest
@testable import Mettle

final class ImageTests: XCTestCase {
    /// Encodes raw pixels; `orientation` is only recorded in the file, as a phone does.
    private func file(_ bytes: [UInt8], width: Int, height: Int, space: CGColorSpace, type: String = "public.png", orientation: Int = 1) throws -> Data {
        let channels = space.numberOfComponents
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8*channels, bytesPerRow: width*channels, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data,type as CFString,1,nil))
        CGImageDestinationAddImage(destination,image,[kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
    private func scene(_ asset: ImageAsset) -> MettleScene {
        let w = Double(asset.width), h = Double(asset.height)
        let draw = Draw(paths: [VectorPath("M0 0L\(w) 0L\(w) \(h)L0 \(h)Z")], paint: Paint(kind: "image", image: "photo"), size: Point(w,h))
        return MettleScene(width: w, height: h, root: Node(id: "root", size: Point(w,h), draws: [draw]), images: ["photo": asset])
    }
    private func pixels(_ asset: ImageAsset) throws -> [UInt8] {
        Array(try MetalRenderer(scene: scene(asset)).pixels(width: asset.width, height: asset.height, time: 0))
    }

    /// ImageIO's own thumbnailer applies the stored rotation, so it is an independent check.
    func testStoredRotationIsApplied() throws {
        let width = 32, height = 16
        var quadrants: [UInt8] = []
        for y in 0..<height { for x in 0..<width { quadrants += [x < 16 ? 40 : 200, y < 8 ? 40 : 200, 90] } }
        for orientation in 1...8 {
            let data = try file(quadrants, width: width, height: height, space: CGColorSpaceCreateDeviceRGB(), type: "public.jpeg", orientation: orientation)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData,nil))
            let upright = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: width] as CFDictionary))
            XCTAssertEqual([upright.width,upright.height], orientation >= 5 ? [height,width] : [width,height])
            let canvas = try XCTUnwrap(CGContext(data: nil, width: upright.width, height: upright.height, bitsPerComponent: 8, bytesPerRow: upright.width*4,
                space: try XCTUnwrap(upright.colorSpace), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.draw(upright,in: CGRect(x: 0, y: 0, width: upright.width, height: upright.height))
            let expected = Array(UnsafeRawBufferPointer(start: try XCTUnwrap(canvas.data), count: upright.width*upright.height*4))
            let native = try pixels(ImageAsset(data: data, width: upright.width, height: upright.height))
            for (x,y) in [(3,3),(upright.width-4,3),(3,upright.height-4),(upright.width-4,upright.height-4)] {
                let at = (y*upright.width+x)*4
                XCTAssertEqual(Int(native[at+2]), Int(expected[at]), accuracy: 12, "red, orientation \(orientation) at \(x),\(y)")
                XCTAssertEqual(Int(native[at+1]), Int(expected[at+1]), accuracy: 12, "green, orientation \(orientation) at \(x),\(y)")
            }
        }
    }
    /// Figma shows the numbers in the file, whatever profile it carries.
    func testColourProfilesAreIgnored() throws {
        for name in [CGColorSpace.displayP3, CGColorSpace.adobeRGB1998, CGColorSpace.sRGB] {
            let data = try file([200,120,60, 0,255,0], width: 2, height: 1, space: try XCTUnwrap(CGColorSpace(name: name)))
            XCTAssertEqual(try pixels(ImageAsset(data: data, width: 2, height: 1)), [60,120,200,255, 0,255,0,255], "\(name)")
        }
        // A two-color palette PNG tagged as Display P3, as image compressors write them.
        let palette = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABAQMAAADO7O3JAAABWGlDQ1BJQ0MgUHJvZmlsZQAAeJx9kLFLw1AQxr9WpaB1EB0cHDKJQ5SSCro4tBVEcQhVweqUvqapkMZHkiIFN/+Bgv+BCs5uFoc6OjgIopPo5uSk4KLleS+JpCJ6j+N+fO+74zggOW5wbvcDqDu+W1zKK5ulLSX1jAS9IAzm8Zyur0r+rj/j/T703k7LWb///43Biukxqp+UGcZdH0ioxPqezyXvE4+5tBRxS7IV8onkcsjngWe9WCC+JlZYzagQvxCr5R7d6uG63WDRDnL7tOlsrMk5lBNYxA48cNgw0IQCHdk//LOBv4BdcjfhUp+FGnzqyZEiJ5jEy3DAMAOVWEOGUpN3ju53F91PjbWDJ2ChI4S4iLWVDnA2Rydrx9rUPDAyBFy1ueEagdRHmaxWgddTYLgEjN5Qz7ZXzWrh9uk8MPAoxNskkDoEui0hPo6E6B5T8wNw6XwBA6diE8HYWhMAAAAGUExURch4PDygjEz7phcAAAAKSURBVHicY3AAAABCAEEpN/TvAAAAAElFTkSuQmCC"))
        XCTAssertEqual(try pixels(ImageAsset(data: palette, width: 2, height: 1)), [60,120,200,255, 140,160,60,255])
        let gray = try file([64,200], width: 2, height: 1, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)))
        XCTAssertEqual(try pixels(ImageAsset(data: gray, width: 2, height: 1)), [64,64,64,255, 200,200,200,255])
    }
    func testDamagedMissingOrMislabelledImagesThrow() throws {
        let noise = (0..<64*64*3).map { UInt8(truncatingIfNeeded: $0 &* 2654435761 >> 7) }
        let good = try file(noise, width: 64, height: 64, space: CGColorSpaceCreateDeviceRGB())
        XCTAssertNoThrow(try pixels(ImageAsset(data: good, width: 64, height: 64)))
        for data in [Data(), Data("not a picture".utf8), good.prefix(good.count/2)] {
            XCTAssertThrowsError(try pixels(ImageAsset(data: data, width: 64, height: 64)), "\(data.count) bytes")
        }
        let photo = try file(noise, width: 64, height: 64, space: CGColorSpaceCreateDeviceRGB(), type: "public.jpeg")
        XCTAssertNoThrow(try pixels(ImageAsset(data: photo, width: 64, height: 64)))
        XCTAssertThrowsError(try pixels(ImageAsset(data: photo.prefix(photo.count/2), width: 64, height: 64)))
        XCTAssertThrowsError(try pixels(ImageAsset(data: good, width: 32, height: 32)))
        XCTAssertThrowsError(try pixels(ImageAsset(data: good, width: 100_000, height: 64)))
        let gif = try file(noise, width: 64, height: 64, space: CGColorSpaceCreateDeviceRGB(), type: "com.compuserve.gif")
        XCTAssertThrowsError(try pixels(ImageAsset(data: gif, width: 64, height: 64)))
        var missing = scene(ImageAsset(data: good, width: 64, height: 64)); missing.images = nil
        XCTAssertThrowsError(try MetalRenderer(scene: missing))
    }
    func testImagesNeedFormatVersion4() throws {
        let asset = ImageAsset(data: try file([1,2,3], width: 1, height: 1, space: CGColorSpaceCreateDeviceRGB()), width: 1, height: 1)
        var document = SceneDocument(scenes: [scene(asset)])
        XCTAssertEqual(document.version, 4)
        XCTAssertNoThrow(try SceneDocument.decode(JSONEncoder().encode(document)))
        document.version = 3
        XCTAssertThrowsError(try document.validate())
    }
}
#endif
