# Layer blur references

Two frames made in Figma for this project on 2026-12-25 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders at 2x. Never replace them with Mettle output.

- `layers`: blur radius 4 to 40, strokes, shadows on the blurred layer in either effect order, text, clipping inside and outside the blur, opacity, rotation, groups, nested blurs, a shape crossing the canvas edge.
- `shadows`: drop, inner and hidden shadows on a frame whose child is blurred, blurred frames whose child casts a shadow, a blurred gradient.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
