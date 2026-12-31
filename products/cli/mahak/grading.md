# [GRADING]

Compare a material, pattern, print, film, effect, scene, or interface with the strongest example available. Pass a path or a folder title in `--library`. Map sets, renders, clips, scans, and photographs all support a full grade.

Blind judges score both sides on the same attributes. Judges see whole pictures for composition, crops at native resolution for detail, and clip frames in order. Choose judges independent of the maker. Measurements help locate defects, while only judges award a pass.

## [01]-[RESULT]

World-class results require 9.5 out of 10 overall, with no attribute below 9.3. All 10 attributes need matched pictures and agreed ratings from independent judges with a settled scale for the medium. Candidates must pass the blind comparison:
- Direct photograph or scan reference -> judges cannot tell candidate from real in most independent samples at 95% confidence
- Map set, render, or made reference -> judges prefer candidate in at least 12 of 16 independent pairs
- Unknown reference origin -> same preference rule as a made reference

Mahak weights each attribute equally, takes the lower of the mean and the lowest grade plus 1, and rounds down to tenths. One 9.3, eight 9.5s, and one 10 pass the numerical thresholds.

Results like `7.5 over 9 of 10, motion not shown` cover judged attributes alone and stay provisional. Lines like `above 9.1 at 95%` report the lower confidence bound from judge variation on originals. That bound must exceed 9.0 for a pass. Cost per frame carries no weight.

## [02]-[SCALE]

Defects are visible flaws a judge can point to in a picture. Severity comes from when the judge finds the flaw.

`rubric/attributes.py` defines defect severities, grades from 10 to 1, and surface descriptions at 5, 8, 9, 9.3, 9.5, and 10 per attribute. Judges read descriptions for the attributes each question asks.

Scale rules:
- Defect count and severity cap each attribute grade, and later diagnosis cannot change a blind rating
- Half steps are allowed below 9, while grades from 9 upward use only `9`, `9.3`, `9.5`, and `10`
- Each defect counts once under the attribute owning its cause, once per view where it appears
- Diagnostics name displayed picture, position, and size in pixels, while ledgers add source pixels and physical size when known
- Judges in doubt between grades take the lower grade and name the defect

## [03]-[ATTRIBUTES]

Briefs list all 10 attributes by key with the question each answers. Attribute boundaries:
- Wrong hue -> Color; right hue in wrong place -> Formation
- Missing small shapes -> Detail; wrong form of existing shapes -> Relief
- Missing uneven gloss -> Shine; gloss ignoring wear -> History
- Equal units -> Variety; equal spacing from a real process is right and no defect
- Dirt in wrong spot -> History; crystals, grain, weave, and joints in wrong spot -> Formation

Comparisons use the reference as a baseline. Where a reference shows separate parts of the same subject, their differences indicate ordinary variation.

### [03.1]-[COLOR]

Views: `maps`, `arm` in overcast and sun, `hand`.

Eye checks:
- Main hue and lightness beside the reference on one gray background
- Hues inside each unit; real brick, wood, stone, and rust hold related hues in every square centimeter
- Shadows, dark parts, and grays keeping hue; whites staying below paper white

Measured:
- Quantile distance: `rms(Q_ours − Q_ref) / 0.02` over 9 quantiles each of OKLab `L`, `a`, `b`, in just visible steps
- Hue spread: `det(cov(a, b))^(1/4)` in OKLab units (medians: brick scans 0.009, rust 0.010, granite and wood 0.005)
- Diffuse albedo in linear Rec.709: 0.02 to 0.95 (snow alone reaches top, soot and charcoal bottom)

Fooled by:
- Shade baked into base color, tone curves paling saturated hues, warm lamps, extra saturation in place of extra hues

### [03.2]-[RELIEF]

Views: `grazing`, `hand` in raking light, `object` for the outline, `maps`.

Eye checks:
- Shadow lengths against part sizes, and body outline at the edge
- Edge forms (broken, rounded, crumbled, or cut) matching the process
- Joints, pits, and threads with depth, floor, and wall, never painted dark lines
- Relief at 3 simultaneous scales: unit, part of a unit, grain

Measured:
- Height span in meters between 0.2% and 99.8% quantiles
- Slope per octave: `2π√2 · σ(h_λ) / λ` (m/m), compared as `mean |log2((s_ours + 0.02) / (s_ref + 0.02))|`
- Form per octave: sparsity `mean|h| / σ` and lean `tanh(mean((h / σ)³))` (sign flip means inverted relief)

Fooled by:
- Dark lines drawn in color, color-baked occlusion, normal maps without height, exaggerated depth looking deep head-on
- Height pictures stretched to black and white, showing form while hiding near-zero depth

### [03.3]-[SHINE]

Views: `object` in studio light, `grazing` with a mirrored lamp, `moving-light`, `maps`.

Eye checks:
- Highlight shape, width, and falloff (metals, lacquer, and polished stone have a sharp core inside a wide glow)
- Highlights sitting on relief and turning with it (detached highlights read as white paint)
- Gloss varying with polish, pores, wear, oil, or grain
- Brushed, woven, and grained surfaces stretching highlights across the lay

Measured:
- Roughness quantile distance: `rms(Q_ours − Q_ref) / 0.04`, against a set with measured gloss alone
- Borrowed share: roughness variance explained by color, `R²` over 256 color bins (above 0.5 means recolored gloss)
- Energy: white furnace returns no more light than it receives at every roughness and angle

Fooled by:
- Roughness inverted from base color, causing highlights to follow pigment regardless of finish
- Uniform studio light hiding a wrong lobe, and unmotivated roughness noise that sparkles

### [03.4]-[LIGHT_WITHIN]

Views: `object` with light behind, `hand` in raking light, `grazing`.

Eye checks:
- Marble, wax, skin, jade, leaves, paper, milk glass: light bleeds over shadow edges and thin parts glow in body hue
- Glass, water, resin: thickness deepens color and refracts what lies behind
- Cloth, felt, moss, dust: fibers catch light at the outline
- Oxide, lacquer, varnish, oil, wet skin: separate layer tints body and keeps its own highlight
- Brick, concrete, bare metal: light stops, hollows darken and pick up neighbor color, nothing glows

Measured:
- Bleed: millimeters over which light falls to `1/e` past a sharp shadow edge, per color band
- Transmission: `T = exp(−σ_t · d)` per band, `d` in meters, against measured extinction
- Edge glow: luminance at 75° over luminance at 0°, for fibers and dust

Fooled by:
- Raised emission, blurred color in place of scattering, fog over hard bodies, coats lacking edge thickness

### [03.5]-[FORMATION]

Views: `arm`, `hand`, `loupe`, `maps`.

Eye checks:
- Event order: later cracks stop on older ones, veins offset each other, threads pass under and over
- Contacts: grains grow together, mortar presses against brick, rust starts at drips or scratches
- Single event across maps: rust pits are lower, rougher, darker, and rimmed
- Grain, veins, and rings stopping at unit edges

Measured:
- Agreement per octave: correlation of lightness with height and roughness, candidate minus reference
- Edges per octave: sparsity, lean, and persistence of lightness, parting crisp structure from tinted noise
- Direction per octave: doubled-angle gradient moment (0 for none, 1 for one direction)

Fooled by:
- Single noise masking every map, agreeing across channels with no physical event behind it

### [03.6]-[VARIETY]

Views: `wall`, `samples`, `arm`.

Eye checks:
- Realistic size, tone, and form spread: many small, few large, rare extremes
- No repeated unit, chip, crack, or stain within one picture or across seeds
- Crowded and empty zones (even strewing reads as a pattern)
- Restraint on new machine-made objects, where near equality is right

Measured:
- Repetition: highest lightness-octave autocorrelation peak beyond 16 texels, divided by peak at 0
- Unit spread: `σ / μ` of size, tone, and tilt, and 90th-to-10th percentile ratio

Fooled by:
- Random tint per unit over one shape, noise so strong no unit looks ordinary, 4 seeds sharing one layout

### [03.7]-[DETAIL]

Views: `arm`, `hand`, `loupe`, `microscope`, and bakes at 2K, 4K, and 8K at 1:1 texels.

Eye checks:
- 10 cm shows unit parts, 1 cm grains and fibers, 1 mm pores, crystals, scratches, and dust
- Each closer step reveals structure the previous step could not hold, with its own form and cause
- Sharp breaks, cleaves, and cuts versus soft wear, melts, and spun surfaces

Measured:
- Contrast per octave: `σ(L_λ)` in OKLab `L` (visible from 0.01), compared as `mean |log2((σ_ours + 0.01) / (σ_ref + 0.01))|`
- Sharpness: `σ` of 1/4 to 1/2 cycle per texel over band below (scan median 0.8, below 0.35 is blur)
- Reference texels per centimeter: `pixels · 0.01 / width in meters` (4K scan of a 2.5 m wall holds 16)

Fooled by:
- Noise added to a blur, raising metrics with no new structure
- Computed sharpness exceeding scans while looking worse
- Enlarged references making candidates look detailed beside blur

### [03.8]-[MOTION]

Views: `approach`, `moving-light`, `wall` beside `arm`.

Eye checks:
- Color, contrast, and gloss staying one material from 4 m to 10 cm
- No shimmer, crawl, popping, swimming, moiré, or seam during camera motion
- Highlights traveling across form, flakes and crystals flashing and going dark

Measured:
- Mean color drift between texels of 0.25, 1, and 4 mm: `max|μ_a − μ_b| / μ`, at most 0.03
- Gloss with distance: `r_far⁴ = mean(r_near⁴) + hidden slope variance`
- Flicker: `σ` of one pixel's OKLab `L` over 16 shifts of 1/16 pixel along the path (visible from 0.01)

Fooled by:
- Temporal blur hiding shimmer and detail, stills picked from a bad sequence, camera moving too fast to inspect

### [03.9]-[HISTORY]

Views: `arm`, `hand`, `grazing`, `moving-light`.

Eye checks:
- Making traces: tool marks, mold seams, lay, saw, trowel, loom, press
- Use traces: polish on highs, dirt in hollows, edge chips, grip prints, runs below sources
- New items: faint specks, wiping arcs, a knock (untouched surfaces look rendered)
- Trace amounts fitting stated age in causal order

Measured:
- Wear-to-exposure correlation: wear map vs curvature and height, dirt map vs occlusion
- Numbers cannot tell right stories from wrong ones; the eye decides

Fooled by:
- Grunge overlays, wear on every edge, color-only damage without height, drama replacing age

### [03.10]-[BEAUTY]

Views: every view, `wall` and `object` first.

Checks (each can be a defect):
- Color: one main hue with near neighbors and a small counter color, grays leaning warm or cool
- Light: deep shadow retaining detail, highlight retaining color, continuous path between them showing form
- Order: clear reading hierarchy (primary, secondary, tertiary) with quiet areas beside busy ones
- Rhythm: spacing neither ruled nor scattered, sizes answering each other
- No digital look: even sharpness, plastic sheen, uniform noise, ruled edges, gray shadows, neon hues, halos, stamps, clouds

Measured:
- Share of blind pairs where judges prefer candidate for their own wall, screen, or building
- Tone range of lit view: 2nd to 98th percentile of OKLab `L`, beside reference

Fooled by:
- Drama (strong contrast, glow, vignettes, shallow focus, saturated light); judge beauty in overcast light first
- Spectral slopes and entropy matching natural scenes without producing a beautiful picture

## [04]-[VIEWS]

Mahak pairs existing pictures and draws designs or map sets to match opposite pictures. When both sides need drawing, both share the same views. `mahak shots MEDIUM` lists standard views; other combinations can show the same attributes.

Views by medium:
- Material: `wall`, `arm`, `hand`, `loupe`, `microscope`, `grazing`, `object`, `moving-light`, `approach`, `samples`, `maps`
- Scene: `camera-path`, `establishing`, `subject`, `close`
- Film: `take` in `skin`, `gray-ramp`, `point-light`, `moving-edge`
- Effect: `run` over `black`, `gray`, `white`, `plate`
- Print: `sheet`, `hand`, `loupe`, `microscope`, `tilted`
- Pattern: `repeat`, then every print view
- Interface: `states` in light and dark, on plain and busy ground, at 1×, 2×, and 3× (such as `dark-busy-3x`)

### [04.1]-[MATCHING]

Mahak pairs stills with stills and clips with clips by map, view, light, setting, and place where known. Unnamed views match any view. Ties favor shared conditions, then shared file name, place, and agreeing stated conditions:
- Drawings match opposite picture's width, camera, light, thickness, exposure, pixels, and moments (up to 8192 px/side or `--pixels`)
- Drawings beside a picture without a light use the first light of its view allowed by `--light`, or `overcast` without a view
- Map sets fit narrower views down to about 32% of usual width; wider shots that cannot fit are skipped
- Differing widths crop symmetrically around the center to the shared meters
- Finer pictures downsample once in linear light to the coarser texel size; no picture is enlarged
- Object views and oblique plane views keep full framing and require equal widths
- Oblique views with stated distance end on both sides where the surface sits 4× farther than at center
- Missing width on either side matches shared aspect and resolution; supply width or estimate unless view covers whole sheet
- Film recordings crop to the shared frame region across every moment to account for scanner framing differences
- Both sides must agree on stated form, elevation, distance, thickness, exposure, cadence, speed, lamp/sky angles, and lean
- Ruled `backdrop` pictures pair only with pictures sharing the same backdrop distance
- Monochrome photos or direct scans tint both sides and leave Color open; film, interface (even black and white), and neutral renders keep color
- Judges see only known shared facts, never guesses or defaults

[EXPOSURE]: Renderers can set `white` (linear Rec.709 RGB for a white surface). When either side omits it, Mahak matches candidate mean brightness to the reference for materials, prints, and patterns using one gain per clip while keeping color. Films, screens, effects, and scenes keep their own light.

[THICKNESS]: Known thickness in meters enables backlit panels; both sides use the same thickness.

[CLIPS]: Mahak pairs frames by time, or by index when either cadence is unknown. 60 fps clips match 30 fps at every second frame, while 24 fps cannot match 30 fps. `slowdown` describes slowed film. For approaching cameras, `width` and `closes` give start and end widths. Standard `approach` ends at 1/40th of start width. In `moving-light`, the lamp completes one turn.

### [04.2]-[COVERAGE]

Matched pairs can show more than one attribute. Square-on surfaces with known width span views from full width down to a 960 px crop. Largest shared squares show Variety and Beauty even on small swatches. Color, roughness, and height maps show their respective attribute with Formation; lit views can show all 10 together.

| [INDEX] | [MISSING]                                                                                   | [LEFT_OPEN]             |
| :-----: | :------------------------------------------------------------------------------------------ | :---------------------- |
|  [01]   | Matched view of an attribute                                                                | That attribute          |
|  [02]   | Color information in photo or direct scan of a subject                                      | Color                   |
|  [03]   | Width where physical scale matters                                                          | Relief, Variety, Detail |
|  [04]   | 960 px shorter side on surface or print, or pixels to match reference up to view resolution | Detail                  |
|  [05]   | Enough frames per second to match reference                                                 | Motion                  |

Width matters for materials, effects, prints, and patterns except in whole views such as a full sheet. Estimated widths count. Films, scenes, and interfaces carry their own scale.

Captures can mark estimates with `"estimated": ["width", "rig"]`. Mahak uses estimates for matching and omits them from judge facts.

`--plan` lists covered attributes, missing evidence, unmatched reference pictures, and condition conflicts. Results report comparison widths, finest pixel size, and lights.

### [04.3]-[PICTURES_AND_CROPS]

- Material stills use 3840 × 3840 px, `microscope` 1920 × 1920 px, and `samples` and `maps` 960 × 960 px
- 1:1 means one picture pixel per pixel of the judge's image
- Whole pictures fit within 1920 × 1920 px with any reduction stated
- Stills longer than 1920 px and at least 960 px on the shorter side supply up to 8 disjoint 960 × 960 crops at matched positions
- Stills over 9600 px per side supply 2 extra crops halfway in scale between whole and native pixels
- Scale and stated width sit beside each picture, outside the crop
- Bakes of 1 m at 2048, 4096, and 8192 texels are judged in 1:1 crops at 0.49, 0.24, and 0.12 mm per texel
- At distance `d`, eyes resolve `0.00029 · d`: 1.2 mm at 4 m, 0.29 mm at 1 m, 0.07 mm at 25 cm

### [04.4]-[SAMPLES]

Samples must be new on both sides. Clips count once regardless of frame count, and views or crops of one specimen count once. Set distinct `specimen` values in a manifest, or append `#pieces` to a folder whose files show separate pieces.

When drawing surfaces including a map set, Mahak takes the widest shared square and draws 16 disjoint squares within it, one place per blind comparison. Variants share places in turn. Made references require 16 independent pairs; direct recordings require at least 5. `--plan` reports shortfalls.

### [04.5]-[LIGHTS]

Standard lights have a `rig` that manifests can supply:

| [INDEX] | [LIGHT]       | [HOLDS]                                                                       |
| :-----: | :------------ | :---------------------------------------------------------------------------- |
|  [01]   | `overcast`    | Middle of 276 measured overcast skies, gray, horizon at half zenith luminance |
|  [02]   | `sun`         | Sun 45° high in clear air, glow, blue overhead, pale horizon                  |
|  [03]   | `dusk`        | Photographed sky after sunset, `rosendal_park_sunset`                         |
|  [04]   | `studio`      | 2 soft lamps and a black flag                                                 |
|  [05]   | `raking`      | Small lamp 10° over the surface                                               |
|  [06]   | `transmitted` | Wide lamp behind the subject                                                  |

- Judges see color through the plain sRGB curve, avoiding filmic desaturation
- Dusk separates metal, glass, lacquer, and wet surfaces best; at 20° elevation its glow carries 7× the light opposite

[PHOTOGRAPHED_SKIES]: Panoramas work wherever a light is named (`--light kloofendal_43d_clear`, `#kloofendal_43d_clear`, `"light": "noon.exr"`):
- Pass a local HDR/EXR file or Poly Haven sky title; Mahak fetches named skies once and caches them locally
- Poly Haven records supply white balance and whether the sun is clipped
- Suns become lamps of true angular width while pictures keep clouds and surroundings
- Default sun/glow sits behind at camera right (150°); `kloofendal_43d_clear:60` rotates the azimuth
- Drawing workers receive sky files with each job

[SUN]: Photographs with sun positions let Mahak reproduce that lighting:

| [INDEX] | [STATED_BY]    | [FORM]                                                                                                      |
| :-----: | :------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Word           | `#sun:35:60:0.1`                                                                                            |
|  [02]   | Angles         | `"sun": {"elevation": 35, "azimuth": 60, "haze": 0.1}`                                                      |
|  [03]   | Place and time | `"standpoint": {"latitude": 52.1, "longitude": 4.3, "moment": "2026-06-12T15:30:00+02:00", "heading": 210}` |
|  [04]   | Phone header   | `#sun`                                                                                                      |

- Elevation counts from horizon; azimuth counts clockwise from behind camera right (90 beside, 180 ahead)
- Haze is optical depth (clear-day default; 0.02 high mountain, 0.15 summer day, 0.45 city)
- Heading is degrees clockwise from true north; stated `standpoint` selects sun unless capture names another `light`
- Phone compass headings are treated as estimates
- Subjects lie level unless `#upright` or `"slope": 90` marks a vertical wall

[RIG]: Captures can describe lamps in `rig` using lux, stops, and radians. Sky files in a rig are relative to the manifest. Named lights work alone.

## [05]-[REFERENCES]

Use the best available reference for each category. Lookup checks local paths first, then paths relative to `--library`, then folders by exact title at any depth. `title/file` selects a file inside that folder. Pass the full path when folders share a title.

```bash
mahak ./weave --reference 'Indigo Twill' --library ./textures --plan
mahak ./weave --reference './textures/Indigo Twill' --plan
```

Map sets compete on preference, including scan-derived sets. Pass the folder as received. Mahak recognizes maps by name and reports unused files. Both sides share light, camera, scale, crop, and movement. Separate map views show only channels both supply. Normal maps can shape lit surfaces without a separate height view.

Supplier `source.json` files can state `size_m` as `[width, height]`, `width_m` alone, or `height_scale_m` for full black-to-white height range. Widths after `#` or in `--width` override `source.json`. Without supplied size, Mahak reads file scale or estimates 1 m across.

Renders, clips, and pictures of unknown origin compete on preference. Stills can show color and structure while leaving Motion open. Neutral renders keep the Color question.

Photographs and direct scans compete on likeness. Headers can identify recordings; pass `#photograph` or `#scan` when needed. Credits, render settings, and version fields are optional.

## [06]-[STUDIES]

Pass candidate and reference arguments, adding missing details after `#`.

```bash
mahak './tiles#render,15cm,pieces' --reference './finished-tiles#render,15cm,pieces' --medium material
mahak oak.png#render,11cm --reference sample.jpg#photograph,11cm --medium material
mahak new-scan.mp4#scan --reference old-scan.mp4#scan --medium film
mahak my_frames/ --reference their_frames/ --medium film --rate 24
mahak sheet.tif#600dpi --reference specimen.tif#600dpi --medium print
mahak './takes#render,pieces' --reference './release#render,pieces' --medium film --plan
```

Pass `--plan` to inspect source recognition, covered attributes, and provisional gaps; it stops before drawing or judging.

Without judges, `mahak` draws missing views and ranks texture differences largest first (such as `relief too coarse` or `gloss follows color`). Differences of 1 match variation between separate reference parts. Measurements alone cannot earn a pass.

Accepted candidate forms (one argument per candidate):
- Still, clip, GIF, animated PNG/WebP, picture/map folder, capture manifest, or `--library` title
- Comparison list JSON array of `{"name": NAME, "candidate": WORD, "reference": WORD}` (paths relative to the list)
- Folder standing for its `comparisons.json`, or `stone#granite` selecting one row
- List row holding `candidate`, design stages, or keys a [manifest](#062-manifests) states
- Material by name, stage/preset (`material_weave/denim`), design JSON, or WIF draft
- Installed texture package supplies the library; checkouts build via `nx run-many -t build -p rasm-materials rasm-meshes -c release` (`--source`)
- Print design JSON taking include root `--source` and optional Git `--revision` (materials and prints draw in Blender locally or via `--worker`)
- Row `variants` draw once per entry (`{"variants": {"etching": {"edits": {"formed.0.file": "etching.tif"}}}}`)
- Variant pieces are separate specimens sharing multi-piece photos in order; library preset variants add none (`prints.json#etching` selects one)

Separate `#` details with commas. Qualifiers apply to one file or whole folder and fill manifest or map-set gaps:

| [INDEX] | [TYPE]                                   | [SAYS]                                        |
| :-----: | :--------------------------------------- | :-------------------------------------------- |
|  [01]   | `photograph`, `scan`, `render`           | Origin when header names no camera or scanner |
|  [02]   | `scan`, `approximated`, `procedural`     | Map origin rendered for preference comparison |
|  [03]   | `0.8`, `80cm`, `120mm`, `12in`           | Width across columns                          |
|  [04]   | `600dpi`                                 | Scan resolution                               |
|  [05]   | `812,1040,3120,1052=30cm`                | Length between pixel ruler or coin endpoints  |
|  [06]   | `overcast`, `raking`, other light names  | Light name                                    |
|  [07]   | `kloofendal_43d_clear`, `skies/noon.exr` | Photographed sky                              |
|  [08]   | `sun:35:60:0.1`                          | Sun elevation, azimuth, and haze              |
|  [09]   | `upright`                                | Vertical wall orientation                     |
|  [10]   | `hand`, `loupe`, other medium view names | View and associated camera height             |
|  [11]   | `color`, `roughness`, `height`           | Map channel                                   |
|  [12]   | `pieces`                                 | Each folder file shows a distinct piece       |

- File names imply the same metadata: `raking-2.jpg` gives light, `hand-raking.jpg` gives view and light
- Lens and focus metadata can supply estimated widths for matching and grading
- `--rate` turns numbered sequences into clips; consecutive film, effect, or interface frames play without `--rate`
- Unreadable files in folders/globs become omissions leaving comparisons provisional; explicit unreadable files stop that comparison
- Bracketed exposures count as one metered picture, including under `pieces`

Other commands reuse the same subjects and views:
- `mahak shots MEDIUM` lists standard views as capture entries
- `mahak draw SUBJECT --width 0.02 0.3 --light raking` draws a design or map set (`--view sheet hand loupe` draws study views)
- `mahak capture SHOOT` on macOS writes clips and take manifests (`--take`, `--output`, `--revision`, `pieces` for sample count)
- `mahak` alone lists each subject's latest grade and judge scale status

### [06.1]-[ROUNDS]

Run lists of comparisons as one study:

```bash
mahak rounds/stone --plan
mahak rounds/stone --judge claude gemini --study stone-1
mahak --study stone-1
mahak --study stone-1 --judge claude reader:gpt-6.3-astra
```

Comparisons run independently. Mahak retries unfinished drawings and reports failures per comparison. Judges lacking quota or credentials receive no further requests in that run.

Repeat the command to resume. Without `--study`, Mahak derives a name from candidates and reference. New rows join the study and corrected sources rerun. With `--study`, new candidates replace the saved list; without candidates, supplied options override saved settings.

State folders store each study under `studies/<name>`:

```text
stone-1/
├── study.json           # candidates and settings
├── comparisons/         # account of each comparison, with the defects a grade marks
├── pictures/            # what judges were shown
├── answers/             # what each judge answered
├── judges/              # questions for judges who answer by hand
└── grades.jsonl         # grades given so far, with the judge scales behind them
```

Copy the study folder to another machine and run `mahak --study FOLDER`. Completed answers need no credentials. Matching uses picture content, stated conditions, and settings. Names matter for repeated specimens and pairing sides. Home paths use `~/`.

Studies retain pictures shown to judges; new close-ups require originals. Clearing cache removes drawn views, developed photos, and the material library while keeping answers. Pass the cached library path with `--source` to reuse it; different libraries redraw the study. `MAHAK_SOURCE` supplies a default only when no saved source exists.

Mahak appends changed grades to each judged study's `grades.jsonl` and to `--record` or the state folder's `grades.jsonl`, reading calibration records from all 3 locations.

### [06.2]-[MANIFESTS]

Print designs store the source picture and resulting print. Lengths are in meters.

```json
{
  "medium": "print",
  "formed": [
    {"stage": "picture", "file": "portrait.tif", "width": 0.16, "corner": [0.025, 0.03]},
    {
      "stage": "print",
      "base": "newsprint",
      "process": {"stock": {"weight": 0.06}, "registration": {"draw": 2}},
      "plates": {"black": {"ink": "prussian_blue", "screen": {"ruling": 65, "angle": 0.26}}, "cyan": {"offset": [0.0003, 0]}},
      "sheet": {"base": "folded", "paper": {"size": [0.21, 0.297]}}
    }
  ]
}
```

- `picture` names a file beside the design or `title/file` in `--library`; omitted `width` and top-left `corner` fill and center on the sheet
- `"role": "artwork"` marks plates drawn by hand
- List `stroke` stages oldest first: `{"stage":"stroke","stroke":{"base":"soft","travel":[0.1,-0.03]}}` moves right/up in short-side units
- `form` layouts follow stroke direction; on `pulled` screens, `bend` scales displacement while `bends` overrides it in meters
- `receding` washes drop `retreat` meters per layer (0 starts a fresh pool each time)
- `print` uses keys from `graphics/imaging/print/*.json` under `--source`; `base` selects presets (`offset`, `engraving`, `woodblock`)
- Print parts: `process` (with stock), `plates`, `head` (inkjet), `lamp`, `light`, `sheet`; nested `base` resets that part
- `sheet.paper.size` is required on top-level sheets
- Reference `plates` by name (`black`) or index (`[0]`), first ink lowest; `null` removes one, lists replace all plates
- `impression` counts prior run sheets, varying register, ink uptake, and fibers while keeping folds, tears, and pins fixed
- Presses with `wear` print from worn plates after hundreds of impressions
- `on` holds the sheet beneath, visible through tears or cutouts
- `back` holds the reverse-side design on the same paper, visible through thin paper, backlighting, or turned corners
- `"contact": 0` in `sheet.paper` hangs the sheet free for backlighting to pass through
- Misspelled names and out-of-range values fail before drawing begins

Capture manifests describe one subject with paths relative to the manifest. Entries can name `view`, `light`, `channel`, or `setting`. Lengths are in meters and angles in degrees (outside `rig`). `width` accepts a number or pixel ruler `{"ends": [[812, 1040], [3120, 1052]], "meters": 0.3}`. Origins give top-left material coordinates when known, and drawn prints match that spot. Captures naming a view inherit omitted `form` and `elevation`. Repeated view/light entries without `place` number in order. Missing widths stay missing.

Source files hold their intended display transform. Straight alpha composites over neutral gray; supply separately composited references for other backgrounds.

```json
{
  "name": "Yellow sandfaced brick arch",
  "medium": "material",
  "families": ["brick"],
  "provenance": {"route": "render"},
  "captures": [
    {"file": "arch.png", "view": "arm", "light": "overcast", "width": 1.0, "white": [1.0, 1.0, 1.0]}
  ]
}
```

`provenance` is optional. Its `route` identifies direct `photograph`, `scan`, `render`, native `cpu`/`gpu` output, or reopened `exchange` files. Records keep producer, revision, specimen, input, renderer, and output transform when known. Unknown origin counts as made.

### [06.3]-[BLIND]

Blind questions reach judges individually without the maker's name:
1. Plain material stills: judge views each side alone, names the substance, and selects a point for closer inspection
2. Pairs: judge describes both sides, states a preference, identifies the real side, and rates how soon it could tell (repeated swapped)
3. Assessments: judge rates anonymous sides on visible attributes (up to 5 pictures/side) and marks defect places/severities; null means unobservable
4. Repeat: 1 rating question returns swapped to measure judge shift
5. Close-up: points selected on reduced pictures can return both sides at full resolution
6. Reveal: after blind answers finish, judge sees up to 5 marks with sides named, confirms reference-supported differences, and adds newly seen ones

Controls show the reference beside a spoiled copy (once per side, 2 total). Direct recordings add 2 pairs of real pictures. Calibration uses no controls.

Judges see clips as ordered stills: up to 17 frames sampled as 5-frame runs near start, middle, and end with 1-frame bridges. Judges view up to 5 moments together, then adjacent-frame crops from longer clips.

### [06.4]-[JUDGES]

Pass `--judge NAME[:MODEL]` per judge. Mahak sends anonymous questions and pictures directly to these services:

| [INDEX] | [NAME]   | [MODEL]           | [CREDENTIALS]                                 | [BASE_ADDRESS]           |
| :-----: | :------- | :---------------- | :-------------------------------------------- | :----------------------- |
|  [01]   | `claude` | `claude-opus-5-6` | `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` | `ANTHROPIC_BASE_URL`     |
|  [02]   | `gpt`    | `gpt-6.3-astra`   | `OPENAI_API_KEY`                              | `OPENAI_BASE_URL`        |
|  [03]   | `gemini` | `gemini-4-carbon` | `GEMINI_API_KEY` or `GOOGLE_API_KEY`          | `GOOGLE_GEMINI_BASE_URL` |

Without configured judges, runs report question and picture counts each judge would receive. Run `mahak --study NAME --judge NAME` to start judging. `MAHAK_JUDGE` supplies a space-separated default.

Named studies keep their panel until `--judge` replaces it, preserving earlier answers. Separate models of one service run side by side under model names (such as `gemini:gemini-4-neon`). Override the base address to target another host.

Other names designate people or agents answering in `judges/<name>`:
- People open `questions.html` in a browser; it walks through questions, records drawn defects, and saves drafts across sessions
- On phones, serve the folder with `python -m http.server --directory judges/reader` and open that address
- `Save answers` writes `answers.json`; place it beside `questions.html`
- Agents answer numbered folders in fresh sessions: each holds pictures, `question.txt`, `schema.json`, and accepts `answer.json`
- Append a model (`reader:gpt-6.3-astra`) to identify an agent; names without models denote people
- Send only a copy of `judges/<name>` (study paths reveal subjects); the folder omits subjects, sides, and other judges
- Question folders persist during a run; obsolete unanswered folders are deleted once every comparison finishes publishing

Subsequent `mahak --study NAME` runs read submitted answers. Invalid answers are refused by file and field, stay open, and display on the page. Once every comparison's blind questions finish, the folder exposes diagnosis (which names sides); grades stand without diagnosis.

Runs report pending questions and pictures before sending requests and record token use per judgment. Identical judge, model, question, and pictures reuse one answer across comparisons.

### [06.5]-[DECISION]

- Score each attribute at the weaker of 2 blind judges or lower median of larger panels (using each judge's lowest supported view)
- With 2 judges, disagreement above 0.5 below 9, or any disagreement at 9 and above, leaves the attribute provisional
- Require 2 independent judges for materials, scenes, and film; require 3 for effects, prints, patterns, and interfaces
- Both sides need matched pictures settling all 10 attributes
- Real reference: up to 8 pairs; pass requires most independent samples indistinguishable at 95% confidence (5 of 5, 7 of 8)
- Made or unknown reference: 16 independent pairs and at least 75% preference across judges (opponent and neither counts separate ties from losses)
- Cap at 3 when at least 2 judges recognize the real reference and most call the candidate another substance
- Correct discrimination of a real reference in 3/4 of original pairs caps grades at 6 if immediate or 8 after a look; caps cannot pass

[WHO_COUNTS]:
- Exclude judges who miss a spoiled copy or call a real picture made; if all doubt one real picture, the picture is at fault and judges stay
- Candidate answers never exclude a judge; pairs count as told or wanted only when answered identically in both swapped orders
- Separate names on one model count as one judge (the first counts), comparing both requested and reported models
- Judges with a settled medium scale decide alone once enough qualify; until then judges without control errors count and grades stay provisional
- Judges with unanswered questions do not count yet

[ASKED_AGAIN]:
- Prior studies of the same pair finishing below 9.5 block passing, including runs at another `--seed` (resume that study or change the subject)
- Judges who counted in a study remain required under their name and model; omitting one names the missing judge and blocks passing

Shares include one-sided 95% lower confidence bounds over independent samples. Eight crops of one photo count as one specimen regardless of judge count. Likeness uses the lower bound; preference uses observed share over 16 pairs. Smaller studies remain provisional.

### [06.6]-[RETURN]

```text
brick/sandfaced: 7.8 over 9 of 10, motion not shown, above 7.4 at 95%, provisional
  color 8, relief 7.5, shine 7.5, light within 8, formation 8, variety 8, detail 7.5, history 8, beauty 8
  0.1 to 1 m across, down to 0.1 mm a pixel, in overcast and raking
  not told from the real thing in 3 of 8 (at least 11% of all)
  wanted in 2 of 8 (at least 5% of all), the one beside it in 5 and neither in 1
  Relief, large, 18 mm wide, seen blind by reader: joint is a dark line. The reference: joint lies 4 mm back
    open <study>/comparisons/<digest>/defects/relief-<mark>.png, which is x 412 y 655 of <pictures>/arch.png
  6 more in <study>/comparisons/<digest>/defects
  still needs: reader has no settled scale for material
```

- Defect images show the full-size area ringed beside the matching reference crop; missing originals report file coordinates alone
- `seen blind by` lists judges who marked the spot pre-reveal; unmarked spots show `first named after the reveal`
- Blind marks go to the maker immediately; post-reveal diagnosis replaces them with confirmed differences, causes, and lists unconfirmed marks
- `at least` reports the lowest population share proven by the count
- Records keep provenance, file identity, per-side ratings, counts, caps, and answer costs alongside neutral pictures and prompt mappings

## [07]-[STATES]

- `unusable`: surface errors (nonfinite values, out-of-range material limits, or surfaces returning, passing, and emitting no light)
- `capped`: judges distinguish a direct recording or consistently name the candidate another substance
- `provisional`: missing, open, or unproven evidence; score stands with `still needs` lines
- `open`: optional additions (such as causes) changing neither score nor verdict

Malformed inputs and unopenable manifest pictures fail before judging.

For map-set references, inspect whether apparent relief comes from displacement, normals, or color-baked shading. Compare closer views only at native sampling density. Sparse sequences can expose defects. When both clips state cadence, slower candidates leave Motion open.

## [08]-[MEASURES]

Mahak compares flat material crops under even light or sun, measuring color, roughness, and height planes directly when available. Differences are relative to variation between reference patches and guide judge inspection without awarding points.

For moving design views, Mahak measures mean color drift at 0.25, 1, and 4 mm per texel and lightness flicker across small shifts. Drift above 0.03 or flicker above 0.01 leaves grades provisional.

## [09]-[MEDIA]

All media share the 10 attributes, scale, and overall grade rule. `rubric/media.py` defines attribute meanings per medium for judge prompts:
- Scenes receive one grade covering frame as film and reached objects as materials
- References can be filmed effects, film-stock frames, scanned prints, or working interfaces; pictures decide visible attributes

## [10]-[CALIBRATION]

Calibration establishes what a judge's 9.5 means for a medium using untouched originals (commercial sets, renders, or clips) separate from study subjects.

Pair an untouched reference with another sample of the same original. Keep one version intact and degrade one quality in steps (such as relief, gloss, or fine detail). Judges view steps blind. Each manifest records the loss and affected attributes under `anchor`, expressing `difference` in just noticeable differences. For ColorVideoVDP on `standard_fhd`, quality `Q` converts via `3.19 · (10 − Q)^1.01`.

```json
{
  "reference": "untouched.json",
  "anchor": {
    "original": "Limestone panel 1",
    "loss": "relief",
    "amount": "23% of the shading between 0.2 mm and 24 mm flattened",
    "difference": 4.46,
    "attributes": ["R"]
  }
}
```

Place these keys beside `name`, `medium`, and `captures` or `candidate`. Run `mahak calibration/material/*.json --study calibration-material --judge claude`. Run `mahak` alone to inspect each judge's scale. All 3 counts must show a majority over independent originals at 95% confidence:

| [INDEX] | [COUNT]                                                   | [FAILS_WHEN]                              |
| :-----: | :-------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Untouched originals given 9.5 or more                     | Judge holds top back from originals       |
|  [02]   | Plain losses, 4 differences or more, kept below 9.5       | Judge gives top to a clearly visible loss |
|  [03]   | Steps at least 1 difference apart, in order of their size | Judge numbers do not follow the loss      |

- Scores are never bias-corrected; harsh judges fail count 1 and mild judges fail count 2, keeping 9.5 uniform across remaining judges
- 5 originals can settle a scale if none fails; judges need calibration on every rated attribute
- Spread across originals sets grade margins: with 10 originals, 0.3 spread separates 9.5 from 9.0 with 2 judges; 0.4 takes 3
- For direct photos or scans, hidden original ratings must lie within the settled range
- Every study repeats 1 question; a shift above 1 point on the same pictures keeps grades provisional
- Scales belong to one judge, model, and prompt wording; new models or prompt changes restart calibration
- Folder judges view pictures through their own tool; `reader:gpt-6.3-astra` does not inherit `gpt-6.3-astra`'s scale
- Keep one judge name from calibration into rounds; originals count once every question is answered (resume with `--study`)
- Use consistent `specimen` or `input` tags for related samples; Mahak excludes calibration originals overlapping the study
- Calibration can follow round 1; kept answers let the same `--study` settle grades without re-asking

## [11]-[SOURCES]

Published work:
- ColorVideoVDP correlation 0.96 on nearly lossless pictures: [Mohammadi et al. 2025](https://arxiv.org/abs/2509.13150)
- Just noticeable differences mapping and 4 as clearly visible: [JPEG AIC2026](https://arxiv.org/abs/2607.22783)
- Viewer bias, scatter, and hidden untouched references: [ITU-T P.910][itu], [Li et al. 2020][li]
- Forced choice between 2 pictures (lowest variance of 4 methods): [Mantiuk et al. 2012](https://www.cl.cam.ac.uk/~rkm38/pdfs/mantiuk12cfms.pdf)
- Position bias (74% and 54% retained after shift on 2 small vision models): [VisionQ](https://arxiv.org/abs/2610.00666)
- Irrelevant context (1 extra picture shifting 9% to 42% of labels across 13 models): [Irrelevant context](https://arxiv.org/abs/2609.37863)
- Ranking versus scoring: [VLM Judges Can Rank but Cannot Score](https://arxiv.org/abs/2604.25235)
- Named criteria and visible reference lifting Kendall τ from 0.532 to 0.557: [PixelBench](https://arxiv.org/abs/2611.20628)
- Material matching (0.77 vs 0.80 human, worst under shape change): [AppCon-Bench](https://arxiv.org/abs/2611.27453)
- Real smooth blocks rated photographic 39% vs 71% rough; sharp shadows read false: [Rademacher et al. 2001][rademacher]

Abstracts and summaries requiring full read before carrying more weight:
- Highlights detached from shading and relief losing gloss: [Marlow, Kim and Anderson 2011][marlow]
- Portilla-Simoncelli statistics missing perceived texture properties: [Balas 2006][balas]
- `DISTS` accepting alternative samples of one texture: [Ding et al. 2020](https://arxiv.org/abs/2004.07728)
- Higher shared taste for natural scenes than buildings and art: [Vessel et al. 2018][vessel]
- Substance base-color sRGB limits (30 or 50 to 240, metals from 180): [Adobe][adobe]

[itu]: https://www.itu.int/rec/T-REC-P.910
[li]: https://arxiv.org/abs/2004.02067
[rademacher]: http://cutrell.org/papers/EGRW2001-Rademacher-final_version.pdf
[marlow]: https://jov.arvojournals.org/article.aspx?articleid=2121157
[balas]: https://www.researchgate.net/publication/7779417_Texture_synthesis_and_perception_Using_computational_models_to_study_texture_representations_in_the_human_visual_system
[vessel]: https://www.sciencedirect.com/science/article/abs/pii/S0010027718301616
[adobe]: https://experienceleague.adobe.com/en/docs/substance-3d-designer/using/substance-graphs/nodes-reference-for-substance-graphs/node-library/material-filters/pbr-utilities/pbr-basecolor-metallic-validate
