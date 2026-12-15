# FielvioPhone icon

Phone handset with opposing translation arrows. The two Fielvio apps share a deep petrol background, warm white symbol and mint accent. Each has a distinct silhouette.

## Source and consumers

`../Resources/AppIcon.png` is the only editable icon master: 1024 x 1024, RGB, opaque PNG. Replace it when updating the icon; do not edit generated copies. iOS applies its own corner mask.

- `scripts/generate_project.py` packages the master into AppIcon and BrandIcon asset catalogs. BrandIcon appears on the login screen.
- Existing app screenshots remain authentic captures; they are not generated icons.

## Provenance

Created on 2026-11-17 using the built-in OpenAI image generator. The generated 1254 x 1254 RGB image was resized to 1024 x 1024 with macOS `sips`; no additional creative changes were made.

Generated source SHA-256: `cc87e95d53c3ca37582cd8b01afef1858ede33713932da4ef12c798fa4c25e3d`.

Packaged master SHA-256: `c916cc7a29744787ae145442ea924aa9741fde61632ae761b081f9c0bcd71a89`.

## Exact generation prompt

```text
Use case: logo-brand. Deliver one production-ready square 1024x1024 opaque iPhone app icon master, full bleed to all four square edges. The operating system applies the rounded corner mask; do not draw an outer rounded tile, margin outside a tile, or presentation mockup. Sophisticated restrained Scandinavian productivity app family, clean optical geometry, strong recognition at 24px, broad rounded strokes and generous spacing, subtle low-contrast smooth deep petrol teal background #092F34 to #164B50, warm off-white #F4F8F4 primary mark, small mint #69D6C5 accent. Flat crisp symbol with an extremely subtle inset material depth only, no neon, no glow, no reflections, no tiny detail, no characters, no letters, no words, no labels, no watermark. Center the whole main mark optically within a 68% safe area. The family brand is Fielvio. Specific app FielvioPhone translates outgoing telephone calls in both directions. Design one confident off-white telephone handset tilted naturally from upper-left to lower-right. Beside its inner opening integrate two simple broad mint arrows pointing in opposite horizontal directions, conveying mutual translation. Keep the handset dominant and instantly recognizable. Limit to the handset and two clear arrows as a compact unified centered mark, with the same restrained petrol teal backdrop and generous rounded optical geometry described above. Output only the square finished icon.
```
