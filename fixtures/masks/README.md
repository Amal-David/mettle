# Mask references

Three frames made in Figma for this project on 2026-12-25 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders at 2x. Never replace them with Mettle output.

- `shapes`: alpha, vector and luminance masks with solid, half-clear and gradient fills, layer opacity, strokes, shadows and blur; two masks in one parent, hidden masks, groups and frames as masks, a mask as the last layer, a rotated mask, a frosted layer under a mask.
- `nesting`: overlapping and faded layers in a mask group, nested masks, reversed stacking order, masks in clips, faded and blurred parents, frosted layers over and inside masked groups, shadows cast by masked parents.
- `shadows`: photos and a transparent picture as masks, and shadows cast through faded, gradient, blurred and shadowed masks. The Earth photo is NASA's.

One cell each of `shapes` and `nesting` is left out and painted white in the reference, because the exporter refuses it: a mask with a background blur, and a shadow cast through a luminance mask. Figma also masks with the empty part of a letterboxed opaque photo; that is refused too.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
