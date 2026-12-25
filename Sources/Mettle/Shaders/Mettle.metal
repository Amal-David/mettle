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
    float4 color = source.read(p);
    // Figma's brightness for luminance masks, measured. It counts transparency twice.
    if (options.z > 0.5) return float4(sqrt(dot(color.rgb * color.rgb, float3(0.299, 0.587, 0.114))) * color.a);
    float coverage = options.y > 0.5 ? mask.read(p).a : 1.0;
    return color * (coverage * options.x);
}

struct Placement {
    float4 place; // offset, scale, opacity: target pixel times scale plus offset gives the source pixel
    float4 axes;  // directions of the rectangle's sides
    float4 area;  // rectangle to read, in target pixels along those directions
    float4 mode;  // masked, limited to the rectangle
};
// Draws a surface with its own origin and scale. The mask, if any, matches the source.
static float4 placed(float2 position, texture2d<float> source, texture2d<float> mask, constant Placement &u) {
    constexpr sampler pixels(coord::pixel, address::clamp_to_zero, filter::linear);
    // One linear read averages 2 x 2 pixels, so a smaller copy needs this many per side.
    int taps = max(1, int(u.place.z / 2));
    float spacing = u.place.z / taps;
    float2 first = position * u.place.z + u.place.xy - spacing * (taps - 1) / 2;
    float2x2 along = transpose(float2x2(u.axes.xy, u.axes.zw));
    // Half a source pixel inside, so that reads never mix in what lies outside.
    float2 low = u.area.xy + 0.5f / u.place.z, high = u.area.zw - 0.5f / u.place.z, middle = (u.area.xy + u.area.zw) / 2;
    float4 color = float4(0);
    for (int y = 0; y < taps; ++y) {
        for (int x = 0; x < taps; ++x) {
            float2 p = first + float2(x, y) * spacing;
            if (u.mode.y > 0.5) {
                float2 q = along * ((p - u.place.xy) / u.place.z);
                p = (clamp(q, min(low, middle), max(high, middle)) * along) * u.place.z + u.place.xy;
            }
            float coverage = u.mode.x > 0.5 ? mask.sample(pixels, p).a : 1.0f;
            color += source.sample(pixels, p) * coverage;
        }
    }
    if (u.mode.y > 0.5) {
        float2 q = along * position;
        float2 part = saturate(min(q + 0.5f, u.area.zw) - max(q - 0.5f, u.area.xy));
        color *= part.x * part.y;
    }
    return color * (u.place.w / float(taps * taps));
}
fragment float4 fm_placed(VertexOut in [[stage_in]],
                         texture2d<float> source [[texture(0)]],
                         texture2d<float> mask [[texture(1)]],
                         constant Placement &u [[buffer(0)]]) {
    return placed(in.position.xy, source, mask, u);
}

// `coverage` is how much of the target each channel loses.
struct Covering { float4 color [[color(0), index(0)]]; float4 coverage [[color(0), index(1)]]; };

static float brightness(float3 c) { return dot(c, float3(0.3, 0.59, 0.11)); }
static float3 with_brightness(float3 c, float wanted) {
    c += wanted - brightness(c);
    float low = min3(c.r, c.g, c.b), high = max3(c.r, c.g, c.b);
    if (low < 0) c = wanted + (c - wanted) * wanted / (wanted - low);
    if (high > 1) c = wanted + (c - wanted) * (1 - wanted) / (high - wanted);
    return c;
}
static float3 with_saturation(float3 c, float wanted) {
    float low = min3(c.r, c.g, c.b), high = max3(c.r, c.g, c.b);
    return high > low ? (c - low) * wanted / (high - low) : float3(0);
}
static float saturation(float3 c) { return max3(c.r, c.g, c.b) - min3(c.r, c.g, c.b); }
static float3 hard_light(float3 b, float3 s) { return select(1 - 2 * (1 - b) * (1 - s), 2 * b * s, s <= 0.5f); }
// In the order of Node.blendModes.
enum BlendMode { NORMAL, DARKEN, MULTIPLY, LINEAR_BURN, COLOR_BURN, LIGHTEN, SCREEN, LINEAR_DODGE, COLOR_DODGE, OVERLAY, SOFT_LIGHT,
    HARD_LIGHT, DIFFERENCE, EXCLUSION, HUE, SATURATION, COLOR, LUMINOSITY };
// Fitted to Figma, whose soft light is not the W3C one.
static float3 blended(int mode, float3 b, float3 s) {
    switch (mode) {
        case DARKEN: return min(b, s);
        case MULTIPLY: return b * s;
        case COLOR_BURN: return select(select(1 - min(1.0f, (1 - b) / max(s, 1e-6f)), float3(0), s <= 0), float3(1), b >= 1);
        case LIGHTEN: return max(b, s);
        case SCREEN: return b + s - b * s;
        case COLOR_DODGE: return select(select(min(1.0f, b / max(1 - s, 1e-6f)), float3(1), s >= 1), float3(0), b <= 0);
        case OVERLAY: return hard_light(s, b);
        case SOFT_LIGHT: return select(b + (2 * s - 1) * b * (1 - b), max(b - (1 - 2 * s) * (sqrt(b) - b), 0.0f), s <= 0.5f);
        case HARD_LIGHT: return hard_light(b, s);
        case DIFFERENCE: return abs(b - s);
        case EXCLUSION: return b + s - 2 * b * s;
        case HUE: return with_brightness(with_saturation(s, saturation(b)), brightness(b));
        case SATURATION: return with_brightness(with_saturation(b, saturation(s)), brightness(b));
        case COLOR: return with_brightness(s, brightness(b));
        case LUMINOSITY: return with_brightness(b, brightness(s));
        default: return s;
    }
}
// Gives a layer the colour it has after mixing with what lies beneath, then covers with that as usual.
// So the result can wait in a parent's own surface until the parent is faded, clipped or masked.
fragment Covering fm_blend(VertexOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        texture2d<float> beneath [[texture(1)]],
                        constant Placement &u [[buffer(0)]],
                        constant int4 &options [[buffer(1)]]) { // offset to the pixels beneath, mode
    float4 s = placed(in.position.xy, source, source, u);
    float4 b = beneath.read(uint2(int2(in.position.xy) + options.xy));
    if (s.a <= 0) return { float4(0), float4(0) };
    if (options.z == LINEAR_DODGE) return { float4(s.rgb + s.a * b.rgb, s.a), float4(s.a) };
    if (options.z == LINEAR_BURN) {
        float3 wanted = max(s.rgb + b.rgb - s.a * b.a, 0.0f);
        // Can darken further than this much cover allows. Over an opaque backdrop more cover does it,
        // even if the target is a parent's own surface; otherwise the channels lose different amounts.
        float3 lost = max(s.a, select(1 - wanted / max(b.rgb, 1e-6f), float3(0), b.rgb <= 0));
        float alpha = b.a > 0.998f ? max3(lost.r, lost.g, lost.b) : s.a;
        lost = max(lost, alpha);
        return { float4(max(wanted - (1 - lost) * b.rgb, 0.0f), alpha), float4(lost, alpha) };
    }
    float3 color = saturate(s.rgb / s.a), under = b.a > 0 ? saturate(b.rgb / b.a) : float3(0);
    return { float4(mix(color, blended(options.z, under, color), b.a) * s.a, s.a), float4(s.a) };
}

struct FrostPlacement {
    float4 place;
    float4 shape; // offset to the shape's pixels, sigma
    float4 axes;  // as in Placement, in blurred pixels
    float4 area;
};
// Abramowitz and Stegun 7.1.27, within 0.0005.
static float2 erf_approx(float2 x) {
    float2 a = abs(x);
    float2 d = 1 + a * (0.278393f + a * (0.230389f + a * (0.000972f + a * 0.078108f)));
    d *= d;
    return sign(x) * (1 - 1 / (d * d));
}
// Replaces, rather than covers, what is behind the layer's shape: a blurred copy can be more transparent.
fragment Covering fm_frost(VertexOut in [[stage_in]],
                       texture2d<float> blurred [[texture(0)]],
                       texture2d<float> shape [[texture(1)]],
                       constant FrostPlacement &u [[buffer(0)]]) {
    constexpr sampler pixels(coord::pixel, address::clamp_to_edge, filter::linear);
    float coverage = shape.read(uint2(int2(in.position.xy) + int2(u.shape.xy))).a;
    float2 p = in.position.xy * u.place.z + u.place.xy;
    float2 q = transpose(float2x2(u.axes.xy, u.axes.zw)) * p;
    // Nothing outside the rectangle counts, so divide by how much of the blur fell inside it.
    float spread = u.shape.z * M_SQRT2_F;
    float2 inside = 0.5f * (erf_approx((q - u.area.xy) / spread) + erf_approx((u.area.zw - q) / spread));
    float4 color = blurred.sample(pixels, p) / max(inside.x * inside.y, 1e-4f);
    // The estimate is slightly off, which must not make an opaque backdrop see-through.
    color /= color.a > 0.98f ? color.a : 1.0f;
    return { color * coverage, float4(coverage) };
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
                             constant uint3 &from [[buffer(0)]]) {
    uint factor = from.x; // then the output's place in the source
    uint2 origin = uint2(in.position.xy) * factor + from.yz;
    float4 color = float4(0);
    for (uint y = 0; y < factor; ++y) {
        for (uint x = 0; x < factor; ++x) {
            color += source.read(origin + uint2(x, y));
        }
    }
    return color / float(factor * factor);
}
