#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 transform;
    float4 viewportAndSize;
    float4 color;
    float4 gradientRow0;
    float4 gradientRow1;
    float4 paintInfo; // kind, stopCount, paintOpacity, unused
};
struct Stop { float4 color; float4 info; };
struct VertexOut { float4 position [[position]]; float2 uv; };

vertex VertexOut fm_vertex(uint index [[vertex_id]],
                          const device float2 *vertices [[buffer(0)]],
                          constant Uniforms &u [[buffer(1)]]) {
    float2 p = vertices[index];
    float4 world = u.transform * float4(p, 0, 1);
    VertexOut out;
    out.position = float4(world.x * 2 / u.viewportAndSize.x - 1,
                         1 - world.y * 2 / u.viewportAndSize.y, 0, 1);
    out.uv = p / max(u.viewportAndSize.zw, float2(0.00001));
    return out;
}

fragment float4 fm_fragment(VertexOut in [[stage_in]],
                           constant Uniforms &u [[buffer(0)]],
                           constant Stop *stops [[buffer(1)]]) {
    float4 color = u.color;
    int kind = int(u.paintInfo.x);
    if (kind != 0) {
        float3 uv = float3(in.uv, 1);
        float2 g = float2(dot(u.gradientRow0.xyz, uv), dot(u.gradientRow1.xyz, uv));
        float t = kind == 1 ? g.x : 2 * length(g - float2(0.5));
        uint n = uint(u.paintInfo.y);
        color = stops[0].color;
        for (uint i = 1; i < n; ++i) {
            float a = stops[i-1].info.x, b = stops[i].info.x;
            if (t >= b) { color = stops[i].color; continue; }
            float f = b > a ? clamp((t-a)/(b-a), 0.0f, 1.0f) : 0.0f;
            color = mix(stops[i-1].color, stops[i].color, f);
            break;
        }
    }
    float alpha = clamp(color.a * u.paintInfo.z, 0.0f, 1.0f);
    return float4(color.rgb * alpha, alpha); // Premultiplied throughout the render graph.
}

// paintInfo: repeats, silhouette, paintOpacity, unused
fragment float4 fm_image(VertexOut in [[stage_in]],
                        constant Uniforms &u [[buffer(0)]],
                        texture2d<float> image [[texture(0)]]) {
    constexpr sampler once(address::clamp_to_edge, filter::linear, mip_filter::linear);
    constexpr sampler tiled(address::repeat, filter::linear, mip_filter::linear);
    float2 size = float2(image.get_width(), image.get_height());
    float3 uv = float3(in.uv, 1);
    float2 texel = float2(dot(u.gradientRow0.xyz, uv), dot(u.gradientRow1.xyz, uv)) * size;
    float2 dx = dfdx(texel), dy = dfdy(texel);
    float2 perPixel = max(float2(length(float2(dx.x, dy.x)), length(float2(dx.y, dy.y))), float2(1e-6));
    // Figma keeps enlarged pixels crisp: it blends them across one output pixel only.
    float2 seam = floor(texel + 0.5);
    float2 crisp = seam + clamp((texel - seam) / min(perPixel, 1.0f), -0.5f, 0.5f);
    float2 at = select(texel, crisp, perPixel < 1.0f) / size;
    // The half-level bias is fitted to Figma's reduced photos.
    float lod = max(log2(max(max(length(dx), length(dy)), 1.0f)) - 0.5f, 0.0f);
    bool repeats = u.paintInfo.x > 0.5;
    float4 color = repeats ? image.sample(tiled, at, level(lod)) : image.sample(once, at, level(lod));
    if (!repeats) {
        // Smooth the picture's own edges, but only those that fall inside the layer.
        float2 row0 = u.gradientRow0.xy, row1 = u.gradientRow1.xy;
        float2 offset = float2(u.gradientRow0.z, u.gradientRow1.z);
        float2 low = offset + float2(min(row0.x, 0.0f) + min(row0.y, 0.0f), min(row1.x, 0.0f) + min(row1.y, 0.0f));
        float2 high = offset + float2(max(row0.x, 0.0f) + max(row0.y, 0.0f), max(row1.x, 0.0f) + max(row1.y, 0.0f));
        float2 start = select(clamp(texel / perPixel + 0.5, 0.0f, 1.0f), float2(1), low > -1e-4f);
        float2 end = select(clamp((size - texel) / perPixel + 0.5, 0.0f, 1.0f), float2(1), high < 1 + 1e-4f);
        color *= start.x * start.y * end.x * end.y;
    }
    if (u.paintInfo.y > 0.5) return float4(saturate(color.a * 255));
    return color * u.paintInfo.z;
}

vertex VertexOut fm_fullscreen(uint index [[vertex_id]]) {
    const float2 positions[3] = { float2(-1,1), float2(-1,-3), float2(3,1) };
    VertexOut out;
    out.position = float4(positions[index],0,1);
    out.uv = float2(0);
    return out;
}
fragment float4 fm_composite(VertexOut in [[stage_in]],
                            texture2d<float> source [[texture(0)]],
                            texture2d<float> mask [[texture(1)]],
                            constant float4 &options [[buffer(0)]]) {
    uint2 p = uint2(in.position.xy);
    float coverage = options.y > 0.5 ? mask.read(p).a : 1.0;
    return source.read(p) * (coverage * options.x);
}

// place: offset, scale and opacity. Target pixel times scale plus offset gives the layer pixel.
fragment float4 fm_blurred(VertexOut in [[stage_in]],
                          texture2d<float> layer [[texture(0)]],
                          constant float4 &place [[buffer(0)]]) {
    constexpr sampler pixels(coord::pixel, address::clamp_to_zero, filter::linear);
    return layer.sample(pixels, in.position.xy * place.z + place.xy) * place.w;
}

struct Shadow { float4 color; float4 offsets; float4 mode; };
fragment float4 fm_shadow(VertexOut in [[stage_in]],
                         texture2d<float> silhouette [[texture(0)]],
                         texture2d<float> layer [[texture(1)]],
                         constant Shadow &shadow [[buffer(0)]]) {
    // Nothing was cast outside a silhouette's own texture.
    constexpr sampler pixels(coord::pixel, address::clamp_to_zero, filter::linear);
    float cast = silhouette.sample(pixels, in.position.xy + shadow.offsets.xy).a;
    float covered = layer.sample(pixels, in.position.xy + shadow.offsets.zw).a;
    if (shadow.mode.x > 1.5) cast = (1 - cast) * covered;
    else if (shadow.mode.x > 0.5) cast *= 1 - covered;
    float alpha = cast * shadow.color.a;
    return float4(shadow.color.rgb * alpha, alpha);
}

// Average the completed premultiplied render graph. No reference pixels or
// image-library resampling participate in native output.
fragment float4 fm_downsample(VertexOut in [[stage_in]],
                             texture2d<float> source [[texture(0)]],
                             constant uint &factor [[buffer(0)]]) {
    uint2 origin = uint2(in.position.xy) * factor;
    float4 color = float4(0);
    for (uint y = 0; y < factor; ++y) {
        for (uint x = 0; x < factor; ++x) {
            color += source.read(origin + uint2(x, y));
        }
    }
    return color / float(factor * factor);
}
