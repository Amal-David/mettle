# Architecture and extension plan

## Why this is direct export

The export compiler consumes structured Figma geometry, not a screenshot. It writes an owned intermediate representation whose semantics can be extended alongside the renderer. This is a compiler IR, not a conversion into someone else's constrained animation ecosystem. Swift handles source parsing, tessellation, scene traversal and time evaluation; Metal handles vector rasterization, paints, masks and compositing. CoreGraphics/ImageIO only decode image fills and, in the CLI, wrap already-rendered GPU pixels in a PNG.

A self-contained `.metal` file cannot supply an entire application's asset loading, state, animation clocks and resource management. This project's native output is deliberately a **scene package plus a reusable Swift/Metal runtime**. Future ahead-of-time native code generation can be added without changing the fundamental path.

## Source compiler

The plugin snapshots local fill geometry and affine transforms. Source children remain in rendering order; auto-layout geometry is resolved at export size. Paints retain their source indices rather than using draw indices as animation identifiers. Boolean operation children are not re-rendered after resolved parent geometry. Uniform text uses directly exposed source glyph paths when available. Strokes and fallback text are outlined on temporary copies, which are deleted in `finally` blocks. `capture.mjs` is shared by the plugin and live-host validation; it checks property capabilities before accessing proxy getters.

The pure compiler consumes the snapshot and produces draws, clip paths, per-node bindings and compatibility diagnostics. Unknown motion is retained under `sourceMotion` for future implementation, but is not executed. Unsupported motion/effects must not be replaced by fabricated easing, crossfades, screenshots or fake shader effects.

The panel and replay CLI share the same source-bundle compiler. Bundles retain the selected source snapshots, verified component identities, prototype reactions, export options and provenance. A two-state export follows an actual source connection or requires an explicit start state; it preserves the reaction's duration, delay and cubic easing. Optional reference framing uses the original Figma PNG dimensions and captured render bounds to establish an exact common viewport. Reference pixels are comparison evidence and never become scene geometry.

Motion beta getters may not exist in every host. A static design has no invented animation. Transform origin is an explicit export setting because the snapshot path does not establish a per-node source pivot; the report warns when rotation/scale depends on this choice. Independent timeline IDs are rejected until coordination is implemented.

## Native runtime

`MettleCore` is portable Swift. The parser subdivides curves at configurable tolerance. The tessellator splits scan bands at vertices and edge crossings, resolves winding intervals and emits non-overlapping trapezoid triangles within each path. It is a bounded prototype algorithm, not an optimal production tessellator.

`MetalRenderer` prepares meshes once and uploads them as native vertex buffers. Per-frame work evaluates bindings and traverses nodes. Shared Metal functions paint solids/gradients. A group with opacity below one is rendered to an isolated surface before alpha multiplication. Clips use a separately rendered alpha mask. Frame strokes render above children. Drawing commands are recorded in paint order, children are encoded before the surface that samples them, and each surface then takes one render pass, so 4x samples normally stay in tile memory. When more than 96 MiB of finished sibling surfaces are waiting, the parent's pass is split so they can be reused; that split needs ordinary sample storage. The Simulator, non-Apple GPUs and scenes above one million vertices always use ordinary storage. Compiled shaders and pipelines are shared by all renderers on a device. Internal targets are limited to 16 megapixels, which allows raster scale 2 at 1206x2622. Curves are flattened in scene units; when a scene is drawn large enough for the error to exceed a quarter of an internal pixel, the renderer rebuilds its meshes with a finer tolerance and keeps them. Offscreen rendering rebuilds before drawing. Views rebuild on a background queue, draw the current mesh meanwhile and redraw when it is ready. A scene that fails to refine, or would exceed one million vertices, keeps its current mesh, so its curves can show straight segments when enlarged. `validate` reports vertex counts at the default tolerance. Output and intermediate textures use premultiplied alpha.

Shadows follow rules measured from Figma renders in `fixtures/shadows`. The layer is drawn again as a solid silhouette (every visible paint and nested layer counts as opaque, shadows inside it are left out), blurred with `MPSImageGaussianBlur` at 0.43 × radius, then painted under the fills or, for inner shadows, above the children and below the strokes. Offsets follow the canvas axes even on rotated layers. Each silhouette gets a texture sized to the layer plus its blur, which may extend past the canvas so shapes crossing the edge cast correctly; sizes round up to 64 pixels so moving layers reuse textures.

Layer blur follows rules measured from Figma renders in `fixtures/blur`. The finished layer, its own clip and shadows included, is drawn into a texture sized to its content plus the blur's reach, blurred with the same strength as shadows, then multiplied by the layer's opacity. When the blur is wider than 32 output pixels (sigma), the layer is drawn at a half, quarter or smaller size first and enlarged afterwards. Shadows cast by a parent ignore the blur.

Background blur also follows `fixtures/blur`. A frosted layer reads the picture behind its own rectangle (turned with the layer and cut by the clips around it), blurs it at the same strength, and puts the result back wherever the layer paints anything, before drawing its fills. Three rules are easy to get wrong:

- Nothing outside the rectangle contributes. The blur treats the outside as empty and is divided by the share of the Gaussian that fell inside, so edges neither darken nor pick up neighbours.
- A panel never sees another panel's blur, only its fills. When a later panel overlaps an earlier one, the renderer keeps a second copy of the picture without any background blur and reads from that.
- Past the canvas edge the panel sees artwork that continues there over the canvas's own background colour. The root texture grows to hold it, up to 16.7 million pixels. Beyond that, or when the canvas is filled with a gradient, a photo or a see-through colour, only the part inside the canvas counts; a gradient canvas stays within 4 of 255 levels of Figma that way at radius 20, the other two are unmeasured.

A clipped or faded parent is drawn into its own texture, so the renderer first flattens the open parents' pictures to get what the panel sees. Pictures are blurred at 16 bits per channel, at a reduced size for wide blurs.

Masks follow rules measured from Figma renders in `fixtures/masks`. A mask paints nothing itself and covers the layers painted after it, up to the next mask; a hidden mask still ends the one before. The exporter resolves this into `mask: {kind, layers}` on the mask's node, where `layers` counts the siblings that follow it. The renderer draws the mask and those layers into two textures the size of the mask, then multiplies them. The mask is drawn last unless a frosted layer needs it earlier, so it can reuse textures.

- `alpha` uses the mask's finished picture, effects and opacity included.
- `vector` uses the same picture as if every visible paint were opaque, transparent gradient stops and transparent parts of photos included. Layer opacity, shadows and blur still count. Those paints are black, so a luminance mask inside a vector mask hides everything it covers.
- `luminance` uses `sqrt(0.299 r² + 0.587 g² + 0.114 b²)` of the premultiplied colour, times alpha.
- A shadow on a parent is cast by the masked outline as if the mask were opaque.

Blend modes follow rules measured from Figma renders in `fixtures/blend`, and need format version 7. `blend` on a node, paint or shadow names the mode.

- A blended layer is finished first, with its fills, children, shadows, blur and glass, and then blended as one picture. Its opacity applies after the blend.
- It blends with everything painted beneath it at full strength. The fades, clips and masks of its pass-through parents apply to the result.
- "Normal", blended and layer-blurred parents keep the blends inside them to themselves. The exporter writes `blend: "normal"` on a Normal node only when something inside it would otherwise reach through.
- A shape's fills blend with each other first, and its smoothed edge is applied once to the result, so lower fills never show along the edge. The same goes for strokes.
- Layers inside a mask blend only with the mask's own layers. The mask's own blend mode has no effect.

The renderer draws the blended item into its own texture, copies what lies beneath it, as for background blur, and replaces the item's colour with the blended colour before painting it normally. Linear burn can remove more of a see-through backdrop than the item covers, so the shader also returns how much each channel loses. A copy covers the whole surface, and blended items that do not overlap share one until something else is painted.

Image fills follow rules measured from Figma renders in `fixtures/images`. A scene keeps each original PNG or JPEG once in `images`; a paint names one and carries a single matrix from the layer's unit box to the picture's unit box, which the exporter works out for every scale mode. ImageIO decodes the files when the renderer is created, into premultiplied textures with mipmaps. Enlarged pictures blend neighbouring pixels across one output pixel only; reduced ones use mipmaps with a half-level bias. For shadows, any pixel that is not fully transparent counts as opaque.

Two frame-resource slots each have their own completion fence, preventing CPU reuse of that slot before its submitted GPU work finishes. The slot cursor advances only after a successful submission. Each slot pools offscreen textures by explicit dimensions, including single-sample rendering. The renderer exposes explicit-time rendering for regression tests and screenshots, and completed command-buffer timing for offscreen benchmarks. Asynchronous renders do not report a measured GPU duration. It is single-caller-thread code, not a concurrently mutable actor.

High quality (`rasterScale: 2`) doubles the internal width and height while preserving the scene camera and requested output size. The entire clip/isolation graph renders at that size; a final Metal pass averages premultiplied 2×2 pixels before presentation or PNG readback. The larger root color/MSAA textures belong to their fenced frame slots. Internal dimensions and memory remain bounded. Standard (`rasterScale: 1`) is the default; the native manifest records the actual choice. This coverage fix passes all 13 current Community endpoint frames without altering references or gates; see [Community verification](COMMUNITY_VERIFICATION.md).

## Phase 2 completed: a small independent live corpus

Two conformance frames were authored in real Figma, captured through the shared adapter, and rendered independently by Figma as PNG/video. The source snapshots retain geometry, transforms, paints and motion tracks. Source fingerprints confirm the transport did not alter paths/transforms. Goldens never enter the native runtime. The video check uses all 61 source timestamps, with position checks in addition to global RGB error. See VERIFICATION.md for results and limits.

This pass fixed reversed paint order, translation offset semantics, unsupported-proxy reads, and live-host text flatten failures. It reduced default curve tolerance to 0.05 source units and added deterministic replay and frame-sequence output. Full prototype interactions, effect passes, responsive layout and a production corpus were not implemented.

## Extension gates

1. **Real Figma corpus:** Export representative user files, capture reference timestamps, classify all diagnostics, and establish end-to-end pixel differences before claiming source fidelity. Verify text/stroke outline coordinate systems and nonidentity gradient transforms first.
2. **Motion fidelity:** Preserve authoritative per-node pivots, exact source easing, prototype interruption/state behavior, timeline cohorts and explicit unsupported cases. Add analytic spring parameters only when exposed, not guessed from a name.
3. **Effect passes:** Shadows, image fills, layer blur, background blur, masks and blend modes are done. Angular and diamond gradients are next, with isolated source fixtures and goldens. WGSL/Figma shader adaptation is a separate future compiler/host project; no adapter is implemented here.
4. **Native interactions:** Add a state-machine/event layer, transform-aware hit testing and application input bindings without coupling them to rasterization. Keep accessibility semantics in native controls.
5. **Optimization:** Tight offscreen bounds, scissor intersections, batching, persistent uniforms, pipeline caches, tessellation caching and GPU captures. Establish stable color correctness before aggressive batching.
6. **Packaging:** Versioned backward compatibility, resource manifests, a production fuzzing suite, installable binaries and code-signing workflows. Signed binary distribution is not implemented.

For each extension, add a compiler diagnostic test, CPU semantics tests where applicable, native GPU pixel tests, and a real Figma reference fixture. Removing an unsupported-feature error without those tests is not an implementation.

## Acceptance criteria for the next real-file pass

- No error diagnostics in the selected supported test animation.
- Source-node IDs and all animated source fields accounted for.
- Matching dimensions, transform origins and color-space settings documented.
- Reference/native frames compared at start, middle, end and transition interruption points.
- Transparent overlaps tested over both light and dark host backgrounds.
- No GPU validation errors or unbounded resource growth over repeated playback.
- Actual target iPhone/device thermal, memory and frame-time measurements; Mac offscreen results are not substituted.
