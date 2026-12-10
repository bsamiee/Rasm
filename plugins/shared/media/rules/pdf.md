---
trigger: model_decision
description: "Apply for PDF inspection, cleaning, compression, assembly, OCR, outlines, page labels, rendering checks, or PDF/A archiving (qpdf, mutool, pdfinfo, pdffonts, pdfimages, pdftotext, pdftoppm, ocrmypdf, img2pdf, pdfcpu, verapdf)."
---

# [PDF]

- Inventory before any change (`qpdf` exit 3 means warnings): `pdfinfo <in>`, `pdffonts <in>`, `pdfimages -list <in>`, `qpdf --check <in>`
- Rewrite whole and decrypted, saved revisions keep deleted content: `mutool clean -D <in> <out>`
- Merge duplicate fonts and objects: `mutool clean -gggg -z -f -i -Z <in> <out>`
- Recompress without loss by default: `qpdf --object-streams=generate --recompress-flate --compression-level=9 <in> <out>`
- Shrink images with loss: `mutool clean -gggg -z -Z --color-image-recompress-method jpeg:<q> --color-image-subsample-dpi <dpi>,<to> <in> <out>`
- Never clean through `gs -sDEVICE=pdfwrite` or `pdftocairo -pdf`, both drop tags, text layers, and links
- Build from vector pages for real text, then join: `qpdf <a.pdf> --pages . <b.pdf> -- <out>`
- Page images join without re-encoding: `img2pdf --pagesize <w>x<h> -o <out> <pages>`
- Persian OCR keeps zero-width non-joiners with `-l fas --pdf-renderer sandwich`
- Persian text layers return lam-alef reversed through `pdftotext` and `mutool`, read Persian from its source text or from OCR
- Outlines let an agent read one section: `mutool show <in> outline`, `pdftotext -layout -f <a> -l <b> <in> -`
- Long documents without an outline get one: `pdfcpu bookmarks import <in> <bookmarks.json> <out>`
- Page labels match printed numbers: `qpdf <in> --set-page-labels 1:r <n>:D/1 -- <out>`
- Verify render, text, and syntax: `pdftoppm -r 100 -png <x> <img>`, `magick compare -metric RMSE <a> <b> null:`, `qpdf --check <x>`
- PDF/A-2b serves archive copies alone, conversion drops tags, and `verapdf --flavour 2b <out>` checks it
- Convert without OCR or lossy images: `ocrmypdf --mode skip --ocr-engine none --output-type pdfa-2 --pdfa-image-compression lossless <in> <out>`
