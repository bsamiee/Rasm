---
name: media-images
trigger: model_decision
description: "Apply for raster image acquisition, deduplication, color conversion, cropping, scaling, encoding, or metadata (vips, magick, exiftool, cjpegli, jpegtran, oxipng, ssimulacra2, czkawka_cli, gallery-dl)."
---

# [IMAGES]

- Identify format by bytes, never extension: `file <in>`, `exiftool -s -FileType -Orientation -ProfileDescription <in>`
- Fetch the largest original, no edit recovers pixels a thumbnail dropped: `gallery-dl <url>`
- Find duplicates by perceptual hash (exit 11 found), confirm by pixels: `czkawka_cli image -d <dir> -m 1`, `magick compare -metric AE <a> <b> null:`
- Classify first: photograph, toned print, scan, drawing, board, and data imagery each take different edits
- Edits restart from the untouched download, never from an edit
- Decode once to 16-bit sRGB: `vips autorot <in> <t.v>`, `vips icc_transform <t.v> <out.tif> srgb --embedded --intent relative --depth 16`
- Correct measured noise and flat range alone, color casts stay, and a shared look is styling
- Scans crop to their plate and never deskew, line plates without broad tone divide by their paper
- Photographs snap to 1:1, 5:4, 4:3, 3:2, 16:9, or 2:1 when a centered trim stays under 4%
- JPEG crops without re-encoding at offsets in multiples of 16: `jpegtran -copy all -crop <w>x<h>+<x>+<y> -outfile <out> <in>`
- Documents and boards never crop, they trim and pad: `magick <in> -fuzz 3% -trim +repage -background <paper> -gravity center -extent <w>x<h> <out>`
- Downscale in linear light, never upscale: `vips thumbnail <in> <out> <long> --linear --size down`
- Sharpen at final size for one use, after its downscale: `vips sharpen <in> <out>`
- Encode once, photographs 4:2:0 and drawings 4:4:4: `cjpegli <in.png> <out.jpg> -d 1.0 --chroma_subsampling=<420|444>`
- `cjpegli` keeps the color profile and drops XMP, restore it: `exiftool -overwrite_original -tagsFromFile <src.png> -XMP <out.jpg>`
- Score an encode against its source as PNG, `ssimulacra2` fails on JPEG input: `ssimulacra2 <src.png> <decoded.png>`
- Flat graphics stay PNG, compressed with credit kept: `oxipng -o 4 --keep iTXt,eXIf,display <in.png>`
- Repack an unedited JPEG without re-encoding: `jpegtran -copy all -optimize -progressive -outfile <out> <in>`
- Names hold subject, credit goes inside: `exiftool -overwrite_original -XMP-dc:Creator=<a> -XMP-dc:Source=<url> -XMP-dc:Rights=<license> <in>`
- InDesign places JPEG, PNG, TIFF, and PSD, never WebP, AVIF, or JPEG XL
- Rights-reserved pictures inform work, printing one takes its owner's permission
