# Image fill references

Two frames made in Figma for this project on 2026-12-24 (file `dKRxrva7njGnaezwZCp75G`). `*.reference.png` are Figma's own renders at 1x. Never replace them with Mettle output.

- `placement`: Fill, Fit, Crop and Tile, quarter turns, transparency, paint opacity over a solid, text and ellipses, a rotated layer, a Display P3 PNG, a JPEG with a stored rotation, and photos drawn much smaller than their size.
- `shadows`: drop and inner shadows on opaque and transparent pictures, with blur, spread and "show behind transparent areas".

The charts were generated for these tests. The photos are NASA images PIA06193 (NASA/JPL/Space Science Institute) and art002e021278 (NASA), scaled to 1280 pixels.

`node scripts/compile_live.mjs` regenerates `*.figmetal.json`. `ShadowTests` renders them and compares with the references.
