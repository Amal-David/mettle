# Shadow references

Three frames made in Figma for this project on 2026-12-24 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders: `shapes` and `containers` at 2x, `nesting` at 1x. Never replace them with Mettle output.

- `shapes`: offset, blur, spread, stacked and inner shadows, translucent fills, layer opacity, rotation.
- `containers`: frames, groups, text, strokes, gradients that fade out, inner shadows over children.
- `nesting`: shadows inside shadows, paint order, spread by corner type and stroke, blur radius 10 to 80, shapes crossing the canvas edge.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
