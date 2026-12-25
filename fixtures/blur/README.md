# Blur references

Six frames made in Figma for this project on 2026-12-25 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders at 2x. Never replace them with Mettle output.

- `layers`: blur radius 4 to 40, strokes, shadows on the blurred layer in either effect order, text, clipping inside and outside the blur, opacity, rotation, groups, nested blurs, a shape crossing the canvas edge.
- `backdrop`: background blur at radius 4 to 40 under solid, nearly clear, gradient and stroked layers, stacked panels, faded and rotated panels, shadows behind and beside a panel, clipping, layer blur on the same layer.
- `backdrop-overlaps`: layer and background blur on one layer, a panel in a rotated clip, thin and small panels, two panels in a faded parent, overlapping panels in a clip, a panel over blurred ones.
- `backdrop-crossing`: panels that cross the canvas edge.
- `backdrop-gradient`: panels that cross the edge of a gradient canvas, and a frosted group.
- `shadows`: drop, inner and hidden shadows on a frame whose child is blurred, blurred frames whose child casts a shadow, a blurred gradient.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
