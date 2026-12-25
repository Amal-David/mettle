#if canImport(Metal)
import CoreGraphics
import Foundation
import ImageIO
import Metal

/// Decodes a scene's PNG and JPEG files into premultiplied textures with mipmaps.
enum ImageTexture {
    static func load(_ images: [String: ImageAsset], device: MTLDevice, queue: MTLCommandQueue) throws -> [String: MTLTexture] {
        guard !images.isEmpty else { return [:] }
        guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { throw SceneError.gpu("Image upload failed") }
        defer { blit.endEncoding(); command.commit() }
        return try Dictionary(uniqueKeysWithValues:images.map { id, asset in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:asset.width,height:asset.height,mipmapped:true)
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor:descriptor) else { throw SceneError.gpu("Image texture allocation failed") }
            try decode(asset,id:id) { bytes, rowBytes in
                texture.replace(region:MTLRegionMake2D(0,0,asset.width,asset.height),mipmapLevel:0,withBytes:bytes,bytesPerRow:rowBytes)
            }
            if texture.mipmapLevelCount > 1 { blit.generateMipmaps(for:texture) }
            return (id,texture)
        })
    }

    private static func decode(_ asset: ImageAsset, id: String, _ body: (UnsafeRawPointer, Int) -> Void) throws {
        let broken = SceneError.invalid("Image \(id) is damaged or is not a PNG or JPEG file")
        guard let source = CGImageSourceCreateWithData(asset.data as CFData,nil),
              let type = CGImageSourceGetType(source) as String?, ["public.png","public.jpeg"].contains(type),
              let info = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int else { throw broken }
        // Phones store photos sideways and record how to turn them.
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        // Checked before decoding, so a small file cannot expand into a huge picture.
        let turned = orientation >= 5
        guard asset.width == (turned ? height : width), asset.height == (turned ? width : height) else {
            throw SceneError.invalid("Image \(id) does not have the size the scene gives")
        }
        // ImageIO fills the rest of a file that was cut short with blank pixels and does not always
        // say so, even after decoding. Look for the end marker too.
        let end = type == "public.png" ? Data("IEND".utf8) : Data([0xff,0xd9])
        guard let stored = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
              asset.data.range(of:end,options:.backwards) != nil else { throw broken }
        // Figma ignores colour profiles. Device colour spaces copy the stored numbers.
        let device: CGColorSpace? = switch stored.colorSpace?.model {
            case .rgb: CGColorSpaceCreateDeviceRGB()
            case .monochrome: CGColorSpaceCreateDeviceGray()
            default: nil
        }
        let image = device.flatMap { stored.copy(colorSpace:$0) } ?? stored
        // A palette cannot change its colour space, so draw it into a canvas that has the same one.
        let palette = stored.colorSpace?.model == .indexed ? stored.colorSpace?.baseColorSpace : nil
        let space = palette?.model == .rgb ? palette! : CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data:nil,width:asset.width,height:asset.height,bitsPerComponent:8,bytesPerRow:0,space:space,
                                      bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let bytes = context.data else { throw SceneError.gpu("Image decoding ran out of memory") }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        let w = CGFloat(asset.width), h = CGFloat(asset.height)
        // CGContext's y axis points up.
        switch orientation {
        case 2: context.concatenate(CGAffineTransform(a:-1,b:0,c:0,d:1,tx:w,ty:0))
        case 3: context.concatenate(CGAffineTransform(a:-1,b:0,c:0,d:-1,tx:w,ty:h))
        case 4: context.concatenate(CGAffineTransform(a:1,b:0,c:0,d:-1,tx:0,ty:h))
        case 5: context.concatenate(CGAffineTransform(a:0,b:-1,c:-1,d:0,tx:w,ty:h))
        case 6: context.concatenate(CGAffineTransform(a:0,b:-1,c:1,d:0,tx:0,ty:h))
        case 7: context.concatenate(CGAffineTransform(a:0,b:1,c:1,d:0,tx:0,ty:0))
        case 8: context.concatenate(CGAffineTransform(a:0,b:1,c:-1,d:0,tx:w,ty:0))
        default: break
        }
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        body(bytes,context.bytesPerRow)
    }
}
#endif
