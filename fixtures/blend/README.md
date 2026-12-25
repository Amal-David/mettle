# Blend mode references

Five frames made in Figma for this project on 2026-12-25 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders, at 2x except `modes` at 1x, with the cells named in each source file's `note` painted over. Never replace them with Mettle output.

- `modes`: every mode, one row of 40 each, in Figma's order. 17 greys and four colours under black, three greys and white, then five cells where both colours are see-through.
- `structure`: blended layers with several fills, opacity, shadows, layer blur and glass, inside pass-through, clipped, faded, filled, masked, shadowed and blurred frames; blended frames; blended shadows.
- `nesting`: what a blended layer sees inside faded, nested, "Normal" and blended parents, and above and below glass.
- `masks`: blended layers under vector and alpha masks, and inside masks. Blends together with luminance masks are not compared.
- `paints`: blend modes on fills, gradients, strokes and shadows, on faded, blurred, clipped, glass and "Normal" layers.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
