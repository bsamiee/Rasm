---
name: media-pdf
trigger: model_decision
description: "Apply for PDF inspection, cleaning, compression, assembly, OCR, outlines, page labels, rendering, or PDF/A archiving (qpdf, mutool, ocrmypdf, pdfcpu, verapdf)."
---

# [PDF]

- Inventory before any change (`qpdf` exit 3 means warnings): `mutool info <in>` lists page boxes, fonts, and images, `qpdf --check <in>`
- Rewrite whole and decrypted, saved revisions keep deleted content: `mutool clean -D <in> <out>`
- Merge duplicate fonts and objects: `mutool clean -gggg -z -f -i -Z <in> <out>`
- Recompress without loss by default: `qpdf --object-streams=generate --recompress-flate --compression-level=9 <in> <out>`
- Shrink images with loss: `mutool clean -gggg -z -Z --color-image-recompress-method jpeg:<q> --color-image-subsample-dpi <dpi>,<to> <in> <out>`
- Build from vector pages for real text, then join: `qpdf <a.pdf> --pages . <b.pdf> -- <out>`
- Page images join with JPEG kept as-is, an existing `<out>` gets the pages appended: `pdfcpu import 'dim:<w> <h>, pos:c, sc:1.0 rel' <out> <pages>`
- Persian OCR keeps zero-width non-joiners with `-l fas --pdf-renderer sandwich`
- Persian text layers return lam-alef reversed through `mutool`, read Persian from its source text or from OCR
- Outlines let an agent read one section: `mutool show <in> outline`, `mutool draw -q -F txt <in> <a>-<b>`
- Long documents without an outline get one: `pdfcpu bookmarks import <in> <bookmarks.json> <out>`
- Page labels match printed numbers: `qpdf <in> --set-page-labels 1:r <n>:D/1 -- <out>`
- Render pages: `mutool draw -r 100 -o <img>-%d.png <in>`
- PDF/A-2b serves archive copies alone, conversion drops tags, and `verapdf --flavour 2b <out>` checks it
- Convert without OCR or lossy images: `ocrmypdf --mode skip --ocr-engine none --output-type pdfa-2 --pdfa-image-compression lossless <in> <out>`
