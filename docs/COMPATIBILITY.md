# Compatibility contract — v0.3

The code is authoritative. The following describes intentional boundaries, not blanket Figma support.

The October Community pass adds replayable source bundles, verified descendant prototype connections and exact reference viewports. A solid fill may appear or disappear during a transition only when its source geometry is unchanged; the absent endpoint is transparent and retains the original paint index. Path morphing, changing clips and resizing remain blocked. The Community corpus passes source, compiler and 13 native endpoint-frame checks at High quality (raster scale 2); intermediate prototype playback remains unverified. See [Community verification](COMMUNITY_VERIFICATION.md).

| Source feature | v0.3 handling |
|---|---|
| Shape/Boolean fill geometry | Source paths; Boolean operands are not independently drawn. Smoothed corners verified from source geometry. |
| Bézier curves | Adaptive local-coordinate approximation; not pixel-identical Figma tessellation. |
| Holes and concave paths | Nonzero/even-odd native meshes. |
| SVG arc `A` command | Rejected. No silent line-segment replacement. |
| Solid / linear / radial paint | Native shader; ordinary alpha supported. |
| Diamond/angular gradients | Error. |
| Image fills | PNG and JPEG with Fill, Fit, Crop and Tile, quarter turns, transparency and paint opacity, on any supported fill. Compared with two Figma frames in `fixtures/images`. Up to 1024 images, 28 MB as stored in the export and 64 megapixels in total; full use of that takes about 340 MB of graphics memory. |
| Image colors | Color profiles are ignored and the rotation stored in phone photos is applied, as Figma does. |
| Image adjustments, images on strokes or on text that had to be flattened, GIF and other formats | Error. |
| Shadow on an opaque picture that leaves part of its layer empty | Error, unless a filled frame that clips it is behind it. Transparent PNGs cast from their visible pixels. |
| Videos, patterns, shader fills | Error. |
| Blend modes | All of Figma's modes on layers, groups, frames, fills, strokes, gradients, images and shadows. Compared with five Figma frames in `fixtures/blend`. |
| Full-screen blended layer inside a full-screen faded or clipped parent | Can exceed the memory limit, which stops rendering with an error. Seen at 1206×2622 with High quality, and at 3840×2160 when the parent is both faded and clipped. |
| Full-screen shape with rounded or cut corners and several fills, at least one with a blend mode | Exceeds the same memory limit at 1206×2622 with High quality. |
| Blend mode on the exported frame itself | Exported with a warning and left out; there is nothing beneath it. |
| Blend mode that differs between two Smart Animate states | Error. |
| Frame clipsContent | Native child clipping using source fill geometry. |
| Masks | Alpha, vector and luminance masks on any supported layer, group or frame, nested or animated. Compared with three Figma frames in `fixtures/masks`. |
| Background blur on a mask or inside one | Error. Layers the mask covers can have one. |
| Luminance mask inside a layer that has a shadow, or a background blur and no fill of its own | Error; Figma drops the shadow. |
| Alpha or luminance mask with an opaque photo that leaves part of its layer empty | Error; Figma masks with the empty part too. |
| Luminance mask that is one plain, square-cornered rectangle of a single color | Exported with a warning. If it covers everything it masks, Figma ignores its brightness and uses only its opacity; Mettle uses the brightness. |
| Mask that differs between two Smart Animate states | Error if its type or the number of layers it covers changes. |
| Opacity | Native group isolation, including overlapping children. |
| Drop and inner shadows | Supported: offset, blur, color, stacking, “show behind transparent areas”. Compared with three Figma frames in `fixtures/shadows`. |
| Shadow spread | Filled rectangles, full ellipses and frames that clip content. Error on other shapes, with corner smoothing, or with an inner shadow and a center/outside stroke. |
| Animated shadows | Error. |
| Shadow on a scaling layer | Exported with a warning; blur and distance stay fixed, which is unverified against Figma playback. |
| Layer blur | Supported on any supported layer, group or frame. It blurs the layer's strokes and shadows too; a shadow on a parent keeps the sharp outline, as in Figma. Compared with two Figma frames in `fixtures/blur`. |
| Background blur | Supported on any supported layer, group or frame that paints something. Compared with four Figma frames in `fixtures/blur`. |
| Background blur inside a see-through parent that has its own artwork | Error; Figma's own export of this case is inconsistent. A warning instead if the parent's opacity is animated. |
| Background blur over a frame with no fill | Exported with a warning when the frosted layer or a parent is see-through; it can look slightly different there. |
| Progressive blur, animated blur | Error. |
| Blur on a scaling layer | Exported with a warning; the blur's strength stays fixed, which is unverified against Figma playback. |
| Glass, noise, texture | Error; not recreated approximately. |
| Strokes | Temporary-copy outline adapter; rotated outside-stroke geometry and negative local origin verified in live Figma. Other stroke cases need fixtures. |
| Text | Direct uniform glyph paths when available; temporary-copy fallback. Ag8 counters/curves verified live. Missing fonts and mixed colors rejected; no font files included. |
| Independent regional paints | Error where detected. |
| Groups | Layers keep their frame-relative position, including nested and rotated groups. |
| 3D transforms, repeat/transform groups | Error. |
| Display P3 documents | Exported with a warning; color values render as sRGB. |
| Auto layout | Fixed export-size snapshot, not responsive runtime layout. |
| Translation / scale / rotation / opacity | Translation/opacity verified in a live clip. Rotation/scale remain pivot-dependent and unverified against live playback. |
| Solid-color motion | Supported four-component effective-color tracks. |
| Cubic, linear, hold | Preserved as explicit track data. |
| Back easing | Exact source cubic, including overshoot. |
| Spring/unsupported named easing | Error, not replaced with ease-in-out. |
| Mixed easings on one track | Each easing drives the segment arriving at its keyframe, matching the CSS Figma generates. |
| Motion transform origin | Explicit center/top-left export choice and warning; source pivot parity unverified. |
| Style-placed and additive (OFFSET) translation | Supported. See [September Motion update](MOTION_2026_09.md). |
| Independent nested timelines | Error. |
| Animated geometry / path trim / layout / text | Error. |
| A→B translation/opacity/solid color | Supported when hierarchy and geometry match. |
| A→B added/removed/reordered layers, morphs, resizing, rotation/skew/scale | Error. |
| Interactive prototype events | Not exported by the single-scene player; host owns events. |

## Strict versus partial

The plugin returns a report containing severity, code, node ID and message. An error blocks download by default. The native loader also rejects documents containing error diagnostics by default. Both sides require explicit opt-in for partial results (`--allow-partial` in the CLI).

Warnings still matter: an absent Motion API or an explicit pivot choice can require manual source verification even when there are no errors. "Exports successfully" is not a certification of pixel parity.

## Public source references used during implementation

- Figma Plugin API Motion: https://developers.figma.com/docs/plugins/api/Motion/
- Figma node fillGeometry: https://developers.figma.com/docs/plugins/api/VectorPath/
- Figma paint definitions: https://developers.figma.com/docs/plugins/api/Paint/
- Figma flatten API: https://developers.figma.com/docs/plugins/api/properties/figma-flatten/
- Apple Metal: https://developer.apple.com/metal/

The Motion API was documented as beta when this prototype was developed on 2026-09-29. Production compatibility should be rechecked against the running Figma host rather than inferred from static documentation alone.

## Source motion versus A-to-B motion

Live Figma translation keyframes are offsets added to the static transform; A-to-B tracks retain absolute anchors. A resolved Figma binding base may already include the static position. The compiler does not use that resolved value to subtract the offset a second time. Source translation sequences without a leading SET track are rejected until their base semantics have an independent reference. Paint arrays are emitted in API order, bottom to top, as confirmed by the live paint-stack fixture.
