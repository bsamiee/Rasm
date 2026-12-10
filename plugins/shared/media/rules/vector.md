---
trigger: model_decision
description: "Apply for SVG editing, vector optimization, rasterization, tracing, vector PDF export, font subsetting, or text shaping (resvg, svgo, typst, potrace, pyftsubset, hb-shape)."
---

# [VECTOR]

- Embed linked images, links break on a move and never preview: `rg -U --count-matches --pcre2 '<image[^>]+href="(?!data:)' <dir>` finds them
- Size in points with a matching `viewBox`: `<svg width="<w>pt" height="<h>pt" viewBox="0 0 <w> <h>">`
- Text stays live in a font every renderer has, outlines belong to a final export
- Stock svgo merges hatching and rounds line weights, the installed `svgo` applies the drawing config: `svgo -i <in> -o <out>`
- Prove each change by render diff: `resvg -w <px> <in> <a.png>`, `magick compare -metric AE -fuzz 2% <a.png> <b.png> null:`
- Vector PDF with font subsets: `typst compile <page.typ> <out.pdf>` over `#image("<in.svg>")`, check `pdffonts <out>`, `pdfinfo <out>`
- Rasterize dense texture fields alone, line art at 1200 ppi: `resvg --dpi 1200 --background white <in> <out.png>`
- Check glyph coverage, subset fonts: `pyftsubset <font> --text-file=<chars> --layout-features='*' --no-ignore-missing-unicodes --output-file=<out>`
- Trace 1-bit line art from clean scans: `potrace -s <in.pbm> -o <out.svg>`
- Shape Persian as InDesign does, `"g":0` marks a missing glyph: `hb-shape --shapers=ot --output-format=json --no-glyph-names <font> <text>`
