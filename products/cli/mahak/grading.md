# [GRADING]

Compare a material, pattern, print, film, effect, scene or interface with the strongest example of its kind you have. A commercial or free map set, a render, a scan or a photograph can support a full grade. Give its path or its title in a `--library`.

Blind judges score both sides on the same ten attributes. They see whole pictures for composition, crops at native resolution for detail and the frames of a clip in order. Makers never grade their own work. Measurements help locate defects. Only judges can award a pass.

## [01]-[RESULT]

A world-class result takes **9.5 out of 10 overall, with no attribute below 9.3**. All ten need matched pictures and agreed ratings from independent judges with a settled scale for the medium. The candidate must also pass the blind comparison.

- Beside a direct photograph or scan, judges must be unable to tell the candidate from the real thing in a majority of independent samples at 95% confidence.
- Beside a map set, render or other made reference, judges must prefer the candidate in at least 12 of 16 independent pairs. The same rule applies when the origin is unknown.

Mahak gives each attribute equal weight. It takes the lower of the mean and the lowest grade plus one, then rounds down to tenths. One 9.3, eight 9.5s and one 10 pass the numerical thresholds.

A result such as `7.5 over 9 of 10, motion not shown` covers only the attributes judged. It stays provisional. A line such as `above 9.1 at 95%` gives the lower confidence bound from the judges’ variation on originals. The lower bound must exceed 9.0 for a pass. Cost per frame has no weight.

## [02]-[SCALE]

A defect is a visible flaw a judge can point to in the picture. Its severity comes from the moment the judge finds it.

`rubric/attributes.py` holds the three severities, the grades from 10 to 1 and what a surface looks like at 5, 8, 9, 9.3, 9.5 and 10 for each attribute. A judge reads those of the attributes a question asks for.

- Severity of a convincing visible defect helps the judge choose the grade before attribution. A later diagnostic annotation cannot change the blind rating
- Half steps are allowed below 9. From 9 upward only `9`, `9.3`, `9.5` and `10` exist
- Same defect counts under one attribute, the one that owns its cause, once in each view it shows in
- Diagnostics name the displayed picture, position and size in pixels. The ledger adds source pixels and physical size when the frame supplies the conversion
- Judges in doubt between two grades take the lower one and name the defect

## [03]-[ATTRIBUTES]

The brief lists the ten attributes by key with the question each answers.

Boundaries between attributes:
- Wrong hue is Color. Right hue in a wrong place is Formation
- Missing small shapes are Detail. Wrong form of shapes that exist is Relief
- Uneven gloss that is missing is Shine. Gloss that ignores wear is History
- Equal units are Variety. Equal spacing that a real process gives is right, and no defect
- Dirt in the wrong spot is History. Crystals, grain, weave and joints in the wrong spot are Formation

The comparisons below use the reference as a baseline. Where it shows two parts of the same subject, their differences give a sense of how much variation is ordinary.

### [03.1]-[COLOR]

Views: `maps`, `arm` in overcast and sun, `hand`.

Eye checks:
- Main hue and lightness beside the reference on one gray background
- Hues inside one unit. Real brick, wood, stone and rust hold several related hues in every square centimeter
- Shadows, dark parts and grays keep a hue. Whites are not paper white

Measured:
- Quantile distance: `rms(Q_ours − Q_ref) / 0.02` over 9 quantiles each of OKLab `L`, `a`, `b`, in just visible steps
- Hue spread: `det(cov(a, b))^(1/4)` in OKLab units. Brick scans have a median of 0.009, rust 0.010, granite and wood 0.005
- Diffuse albedo in linear Rec.709: 0.02 to 0.95. Snow alone reaches the top, soot and charcoal the bottom

Fooled by:
- Shade baked into base color, tone curves that pull saturated hues to pale, warm lamps, more saturation in place of more hues

### [03.2]-[RELIEF]

Views: `grazing`, `hand` in raking light, `object` for the outline, `maps`.

Eye checks:
- Shadow lengths against part sizes, and the outline of the body at its edge
- Edge forms: broken, rounded, crumbled or cut, as the process leaves them
- Joints, pits and threads with depth, floor and wall, never a line painted dark
- Relief at three sizes at once: unit, part of a unit, grain

Measured:
- Span in meters between the 0.2 and 99.8 percent heights
- Slope per octave: `2π√2 · σ(h_λ) / λ`, meters per meter, compared as `mean |log2((s_ours + 0.02) / (s_ref + 0.02))|`
- Form per octave: sparsity `mean|h| / σ` and lean `tanh(mean((h / σ)³))`. A changed sign is relief upside down

Fooled by:
- Dark lines drawn in color, occlusion baked in color, normal maps without height, exaggerated depth that looks rich from the front
- Height pictures stretched to black and white, which show form and hide a depth of nearly zero

### [03.3]-[SHINE]

Views: `object` in studio light, `grazing` with a lamp mirrored in it, `moving-light`, `maps`.

Eye checks:
- Highlight shape, width and falloff. Metals, lacquer and polished stone have a sharp core in a wide glow
- Highlights sit on relief and turn with it. Highlights apart from the shapes read as white paint
- Gloss varies where polish, pores, wear, oil or grain vary
- Brushed, woven and grained things stretch their highlight across the lay

Measured:
- Roughness quantile distance: `rms(Q_ours − Q_ref) / 0.04`, against a set with measured gloss alone
- Borrowed share: part of roughness variance explained by color, `R²` over 256 color bins. Above 0.5 the gloss is color recolored
- Energy: white furnace returns no more light than it gets, at every roughness and angle

Fooled by:
- Roughness inferred by inverting base color. Look for highlights that follow the pigment regardless of the surface finish
- Uniform studio light, which hides a wrong lobe, and noise in roughness that sparkles without a cause

### [03.4]-[LIGHT_WITHIN]

Views: `object` with light behind, `hand` in raking light, `grazing`.

Eye checks:
- Marble, wax, skin, jade, leaves, paper, milk glass: light bleeds over shadow edges and thin parts glow in the body's hue
- Glass, water, resin: thickness deepens color, and what lies behind bends
- Cloth, felt, moss, dust: fibers catch light at the outline
- Oxide, lacquer, varnish, oil, wet skin: a layer lies over the body, tints it and has its own highlight
- Brick, concrete, bare metal: light stops. Hollows darken and take color from their neighbors, nothing glows

Measured:
- Bleed: distance in millimeters over which light falls to `1/e` past a sharp shadow edge, per color band
- Transmission: `T = exp(−σ_t · d)` per band, `d` in meters, against measured extinction
- Edge glow: luminance at 75° over luminance at 0°, for fibers and dust

Fooled by:
- Raised emission, blurred color in place of scattered light, fog over a hard body, a coat with no thickness at edges

### [03.5]-[FORMATION]

Views: `arm`, `hand`, `loupe`, `maps`.

Eye checks:
- Order of events. Later cracks end on older ones, veins offset each other, one thread passes under another
- Contacts. Grains grow into each other, mortar presses against brick, rust starts at a drip or scratch
- One event in all maps. A rust pit is lower, rougher, darker and has its own rim
- Grain, veins and rings stop at the edge of their unit

Measured:
- Agreement per octave: correlation of lightness with height and with roughness, ours minus reference
- Edges per octave: sparsity, lean and persistence of lightness, which part crisp structure from tinted noise
- Direction per octave: doubled-angle moment of the gradient, length 0 for none and 1 for one direction

Fooled by:
- One noise used as a mask for every map. Maps agree perfectly and no event stands behind them

### [03.6]-[VARIETY]

Views: `wall`, `samples`, `arm`.

Eye checks:
- Sizes, tones and forms spread as in the real thing: many small, few large, rare extremes
- No unit, chip, crack or stain appears twice, in one picture or between seeds
- Crowded and empty areas. Even strewing is a pattern of its own
- Restraint. New machine-made things are nearly equal, and that is right

Measured:
- Repetition: highest autocorrelation peak of a lightness octave farther than 16 texels, over its peak at 0
- Spread of units: `σ / μ` of size, tone and tilt, and the ratio of the 90th to the 10th percentile

Fooled by:
- Random tint per unit over one form, noise so strong that no unit is normal, four seeds that share one layout

### [03.7]-[DETAIL]

Views: `arm`, `hand`, `loupe`, `microscope`, and bakes at 2K, 4K and 8K at 1:1 texels.

Eye checks:
- 10 cm across shows parts of a unit, 1 cm grains and fibers, 1 mm pores, crystals, scratches and dust
- Each step shows structure the step before could not hold, with its own form and cause
- Sharp where the real thing breaks, cleaves or is cut, soft where it wears, melts or is spun

Measured:
- Contrast per octave: `σ(L_λ)` in OKLab `L`, visible from 0.01, compared as `mean |log2((σ_ours + 0.01) / (σ_ref + 0.01))|`
- Sharpness: `σ` of the band from 1/4 to 1/2 cycle per texel over the band below it. Median of scans is 0.8, below 0.35 is blur
- Texels per centimeter of a reference: `pixels · 0.01 / width in meters`. A 4K scan of a 2.5 m wall holds 16

Fooled by:
- Noise. Grain added to a blurred picture raises every number here and shows nothing new
- Our own sharpness. Computed pictures measure sharper than scans while they look worse
- Enlarged references, which make ours look rich beside blur

### [03.8]-[MOTION]

Views: `approach`, `moving-light`, `wall` beside `arm`.

Eye checks:
- Color, contrast and gloss stay one material from 4 m to 10 cm
- No shimmer, crawl, popping, swimming, moiré or seam while the camera moves
- Highlights travel as over a real body, flakes and crystals flash and go dark

Measured:
- Mean color drift between texels of 0.25, 1 and 4 mm: `max|μ_a − μ_b| / μ`, at most 0.03
- Gloss with distance: `r_far⁴ = mean(r_near⁴) + hidden slope variance`
- Flicker: `σ` of one pixel's OKLab `L` over 16 shifts of a sixteenth pixel along the path, visible from 0.01

Fooled by:
- Blur over time that hides shimmer and detail together, stills chosen from a bad sequence, a camera that moves too fast to see

### [03.9]-[HISTORY]

Views: `arm`, `hand`, `grazing`, `moving-light`.

Eye checks:
- Making: tool marks, mold seams, lay, saw, trowel, loom, press
- Use: polish on high places, dirt in hollows, chips at edges, prints near grips, runs below a source
- New things: a few specks, wiping arcs, a knock. A thing nothing ever touched is a render
- Amount fits the stated age, and traces sit in causal order

Measured:
- Wear against exposure: correlation of the wear map with curvature and height, of the dirt map with occlusion
- No number tells a right story from a wrong one, so the eye decides

Fooled by:
- Grunge overlays, edge wear on every edge, damage in color without height, drama in place of age

### [03.10]-[BEAUTY]

Views: every view, `wall` and `object` first.

Five checks, each a possible defect:
- Color: one main hue with near neighbors and a small counter color. Grays lean warm or cool
- Light: deep shadow that holds detail, highlight that holds color, and a full path between them that shows form
- Order: one thing is read first, then a second, then a third. Quiet areas lie beside busy ones
- Rhythm: spacing is neither ruled nor scattered. Sizes answer each other
- No digital look: even sharpness, plastic sheen, even noise, ruled edges, gray shadows, neon hues, halos, stamps, clouds

Measured:
- Share of blind pairs in which judges want ours for their own wall, screen or building
- Tone range of the lit view: 2nd to 98th percentile of OKLab `L`, beside the reference

Fooled by:
- Drama: strong contrast, glow, vignettes, shallow focus, saturated light. Judge beauty in overcast light first
- Spectral slopes and entropy. Values near those of natural scenes do not make a picture beautiful

## [04]-[VIEWS]

When the reference is a picture, Mahak draws the candidate to match it. For two designs or map sets it draws both in the same views. `mahak shots MEDIUM` lists the standard views as capture entries, one JSON line each. Other combinations of pictures can show the same attributes.

Views of each medium:
- Material: `wall`, `arm`, `hand`, `loupe`, `microscope`, `grazing`, `object`, `moving-light`, `approach`, `samples`, `maps`
- Scene: `camera-path`, `establishing`, `subject`, `close`
- Film: `take` in `skin`, `gray-ramp`, `point-light` and `moving-edge`
- Effect: `run` over `black`, `gray`, `white` and `plate`
- Print: `sheet`, `hand`, `loupe`, `microscope`, `tilted`
- Pattern: `repeat`, then each view of a print
- Interface: `states` in light and dark, on plain and busy ground, at 1×, 2× and 3×, as in `dark-busy-3x`

### [04.1]-[MATCHING]

Pictures of one view, light, setting and place stand beside each other. Pictures without a light can stand beside the other whatever that one says, and those without a view beside any. Where several fit, the one that shares most of these is taken, then the file of the same name (`oak.jpg` on both sides), then the one that agrees in most conditions, then the next in order.

- Drawings take the width, camera, light, thickness, exposure, pixel count and moments of the picture opposite, up to 8192 pixels a side or `--pixels`
- Drawings beside a picture without a light stand in the first light of its view that `--light` allows, `overcast` where it names no view
- Map sets a little too small for a view are drawn narrower, down to a third of its width
- Pictures of different widths are cropped to the meters both hold, around the middle
- Finer pictures are reduced once, in linear light, to the texel size of the coarser. No picture is enlarged
- Pictures of an object, and those of a camera that looks along the plane, keep their frame and need equal widths
- Pictures along the plane from a stated distance end where the surface lies four times as far as in their middle, on both sides, as a drawn surface ends there
- Pairs in which a side states no width stand beside each other as wholes
- Recordings of one film are cut to the part of its picture both hold, the same part at every moment, as each scanner frames it its own way
- Form, elevation, distance, thickness, exposure, cadence and speed that both sides state must agree, and so must the angles of lamps and sky and how far the thing leans
- Pictures with a ruled `backdrop` stand beside those with one at the same distance alone
- Both sides are shown in the black and white of a reference without color, and Color stays open
- Judges are told what is known of both pictures of a pair, never a guess or a usual value

[EXPOSURE] A renderer can give `white`, the three linear Rec.709 values for a white surface. Where either side omits it, Mahak matches the candidate’s mean brightness to the reference for materials, prints and patterns. It uses one adjustment across a clip. Color still counts. Films, screens, effects and scenes keep their own light.

[THICKNESS] A known thickness in meters lets Mahak show a panel with light passing through it. Both sides use the same thickness.

[CLIPS]: References decide the size, cadence and length of a clip. Pictures stand together by their time. Clips of 60 pictures a second give every second one beside a phone clip of 30, and those of 24 cannot stand beside 30. Judges see 17 pictures of a clip, runs of 5 at its start, middle and end with one between each, and only those are drawn. A known `slowdown` describes slowed film. Without a cadence Mahak pairs frames by number. A clip that comes nearer states `width` at its start and `closes` at its end, and its own pictures show how fast it came between them. Without `closes`, one of `approach` ends on a fortieth of its width by even steps, and the lamp of `moving-light` turns once around at an even pace.

### [04.2]-[COVERAGE]

An attribute counts as soon as a matched pair shows it. A square-on surface with a width can cover several views, from its full span down to a crop of 960 pixels. A color map shows Color and Formation, a roughness map Shine and Formation, and a height map Relief and Formation. The rendered set can show all ten.

| [WHAT_THE_PICTURES_LACK] | [LEFT_OPEN] |
| :-- | :-- |
| A matched view of an attribute | That attribute |
| Color in the reference | Color |
| Any width where physical scale matters | Relief, Variety, Detail |
| 960 pixels on the shorter side of a surface or print, or enough pixels to match the reference up to the view’s resolution | Detail |
| Enough frames per second to match the reference | Motion |

Width matters for materials, effects, prints and patterns, except in whole views such as a full sheet. An estimated width counts. Films, scenes and interfaces carry their own scale.

Unknown conditions and estimates cost no attributes. A capture can mark estimates with `"estimated": ["width", "rig"]`. Mahak uses them to match pictures and leaves them out of the facts it gives judges.

`--plan` lists what the pictures show and where evidence is missing. An unmatched reference picture or a conflict between stated conditions also appears there. The result reports the widths, finest pixel and lights of the comparison.

### [04.3]-[PICTURES_AND_CROPS]

- Stills with nothing opposite are 3840 × 3840 pixels. `microscope` is 1920 × 1920, as light resolves nothing finer
- 1:1 means one picture pixel for one pixel of the judge's image
- Judges get no picture wider or higher than 1920 pixels, as each model takes that size whole. Larger wholes are averaged down as light, and the question says so
- Pictures reach a judge without loss. Claude refuses one above its limits in place of reducing it
- Stills wider or higher than 1920 pixels give up to eight disjoint crops of 960 × 960, at the same places on both sides
- Stills of more than 9600 pixels a side give 2 more, halfway in scale between the whole and its own pixels
- Scale and stated width stand beside each picture, outside the crop
- Bakes of 1 m at 2048, 4096 and 8192 texels are judged in crops at 1:1 texels, 0.49, 0.24 and 0.12 mm each
- At a distance `d` an eye resolves `0.00029 · d`: 1.2 mm from 4 m, 0.29 mm from 1 m, 0.07 mm from 25 cm

### [04.4]-[SAMPLES]

Counts of pairs prove as much as they show independent samples:
- Real sides count pieces. Photographs and crops of one piece are one sample, other places on it included
- Made sides count places, as a design is a population of places. Drawings stand on places that share none of the surface
- Crops of one place are one sample
- Captures of a made thing count as one sample unless they state their own `specimen`

Test pairs show as many different samples as both sides hold before one comes back. State `specimen` on each capture where a manifest shows more than one piece, or type `#pieces` behind a folder whose pictures each show a piece of its own. A plan says how many samples the pairs hold and how many a claim takes, five beside the real thing and sixteen beside a made one. A design beside eight photographs of eight pieces gives eight independent pairs, and beside eight photographs of one piece it gives one.

### [04.5]-[LIGHTS]

`views/lights.py` states each light as a rig of `rasm.lighting_design`, the record a host writes into a manifest:

| [INDEX] | [LIGHT]       | [HOLDS]                                                                                       |
| :-----: | :------------ | :-------------------------------------------------------------------------------------------- |
|  [01]   | `overcast`    | Middle of 276 measured overcast skies, gray, with half the light of its zenith at the horizon |
|  [02]   | `sun`         | Sun 45° high in clear air, with its glow, blue overhead and pale horizon                      |
|  [03]   | `dusk`        | Photographed sky after sunset, `rosendal_park_sunset`                           |
|  [04]   | `studio`      | Two soft lamps and a black flag                                                               |
|  [05]   | `raking`      | One small lamp 10° over the surface                                                           |
|  [06]   | `transmitted` | Wide lamp behind the thing                                                                    |

- Judges see color through the plain sRGB curve. A filmic curve can pale strong hues
- Dusk parts metal, glass, lacquer and wet things best. At 20° of height its glow holds 7 times the light of the opposite side

[PHOTOGRAPHED_SKIES]: Panoramas light a thing wherever a light is named: `--light kloofendal_43d_clear`, `#kloofendal_43d_clear`, `"light": "noon.exr"`.
- Mahak looks up a title in its local sky catalog and fetches the sky once. A local HDR or EXR file also works
- Records in that list state the white balance of a sky and whether its sun is clipped
- Suns become lamps of their real width, and the picture keeps clouds and surroundings
- Sun or glow stands behind the thing at the camera's right, 150° round, and `kloofendal_43d_clear:60` turns it to another side
- Drawing machines receive the picture with their job

[SUN] When a photograph comes with the position of the sun, Mahak can reproduce that light.

| [INDEX] | [STATED_BY]    | [FORM]                                                                                                      |
| :-----: | :------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Word           | `#sun:35:60:0.1`                                                                                            |
|  [02]   | Angles         | `"sun": {"elevation": 35, "azimuth": 60, "haze": 0.1}`                                                      |
|  [03]   | Place and time | `"standpoint": {"latitude": 52.1, "longitude": 4.3, "moment": "2026-06-12T15:30:00+02:00", "heading": 210}` |
|  [04]   | Phone's header | `#sun`                                                                                                      |

- Heights count from the horizon, and sides from behind the camera toward its right: 90 beside it and 180 ahead of it
- Haze is an optical depth, by default that of a clear day: 0.02 on a high mountain, 0.15 on a summer day, 0.45 over a city
- Headings are degrees from true north toward east. A stated `standpoint` means the sun unless the capture names another `light`
- Mahak treats a compass heading from a phone as an estimate
- Things lie level unless `#upright` or `"slope": 90` tells that they stand as a wall does

[RIG] A capture can describe its lamps in `rig`, in lux, stops and radians. A sky file in the rig is relative to the manifest. A named light works on its own.

## [05]-[REFERENCES]

Choose the best example you have for the category. A bought or free map set, a finished render, a scan or a photograph works by path. With `--library`, a folder title or `title/file` works too.

```bash
mahak material_weave/denim --reference 'Indigo Twill' --library ./textures --plan
mahak material_weave/denim --reference './textures/Indigo Twill' --plan
```

- **Map sets.** Mahak draws both sides with the same light, camera, scale, crop and movement. It uses the stated width, the supplier’s size or the size in the files. With none of these it estimates one meter across. Even a set derived from a scan competes on preference because the judges see a rendering.
- **Renders and other finished pictures.** The candidate competes on preference. A single still might show color and structure beautifully while saying nothing about motion.
- **Photographs and direct scans.** The candidate competes on likeness. A camera or scanner header can identify a recording. `#photograph` or `#scan` identifies one when the header cannot. Any light, width or ruler already in the picture can help match the view.

The origin selects the comparison question. It never limits the attributes. Missing credits, rendering settings and version information leave the grade unchanged.

## [06]-[STUDIES]

Name what was made and what it stands beside, and say behind a name what the picture cannot say itself:

```bash
mahak tiles/ --reference 'museum/#photograph,15cm,pieces' --medium material
mahak oak.png#render,11cm --reference sample.jpg#photograph,11cm --medium material
mahak new-scan.mp4#scan --reference old-scan.mp4#scan --medium film
mahak my_frames/ --reference their_frames/ --medium film --rate 24
mahak sheet.tif#600dpi --reference specimen.tif#600dpi --medium print
mahak material_weave/denim --reference denim-photographs/
```

Add `--plan` to see how Mahak read each source, which attributes the matched pictures show and what would keep the comparison provisional. It stops before drawing or judging.

Without a judge, `mahak` draws what is left to draw and prints how far the textures of both sides stand apart, the furthest first with what each means (`relief too even`, `gloss follows color`). At 1 they differ as much as two parts of the reference do. Numbers find faults and pass nothing.

[WORDS]: Each word names one thing. Several candidates are several words.
- Still, clip, GIF or animated PNG and WebP, folder with the pictures or the maps of one thing, capture manifest, or title in a `--library`
- Comparison list, a JSON array of `{"name": NAME, "candidate": WORD, "reference": WORD}` with paths that start at the list. A folder stands for the `comparisons.json` in it, and `stone#granite` for one row. A row holds a `candidate`, a design by its stages, or what a [manifest](#062-manifests) states
- Materials by name, stage and preset (`material_weave/denim`), design JSON or a weaving draft in WIF. An installed texture package has the library. A checkout builds it by `nx run-many -t build -p rasm-materials rasm-meshes -c release`, and `--source` takes its path
- Prints by design JSON take the include root at `--source` and an optional Git `--revision`. Blender draws materials and prints here or on machines `--worker` reaches
- Designs whose row states `variants` are drawn once for each, `{"variants": {"etching": {"edits": {"formed.0.file": "etching.tif"}}}}`. Each piece is a specimen of its own, and photographs of several things are shared out among them in order, the first piece beside the first real one. Variants that a preset of the library brings along add none. `prints.json#etching` takes one variant of any design

[KNOWN]: What a person knows of a picture or of all in a folder stands behind its name after `#`, by commas. A manifest or a map set takes it for what it leaves out.

| [INDEX] | [TYPE]                                             | [SAYS]                                                         |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | `photograph`, `scan`, `render`                     | What it is, where its header names no camera or scanner        |
|  [02]   | `scan`, `approximated`, `procedural`               | How the maps of a set were made: measured, guessed or computed |
|  [03]   | `0.8`, `80cm`, `120mm`, `12in`                     | Length its columns span                                        |
|  [04]   | `600dpi`                                           | Resolution of a scan                                           |
|  [05]   | `812,1040,3120,1052=30cm`                          | Length between two pixels, a ruler or a coin in it             |
|  [06]   | `overcast`, `raking` and every other light         | Its light                                                      |
|  [07]   | `kloofendal_43d_clear`, `skies/noon.exr`           | Photographed sky it stands under                               |
|  [08]   | `sun:35:60:0.1`                                    | Sun over it, by height, side and haze                          |
|  [09]   | `upright`                                          | Thing stands as a wall does                                    |
|  [10]   | `hand`, `loupe` and every other view of the medium | Its view, with the height of the camera that belongs to it     |
|  [11]   | `color`, `roughness`, `height`                     | Map it shows                                                   |
|  [12]   | `pieces`                                           | Each picture of the folder shows a piece of its own            |

- File names tell the same: `raking-2.jpg` its light, and `hand-raking.jpg` its view and light
- Lens and focus can supply an estimated width for matching and grading
- Numbered pictures are a clip where `--rate` plays them, and in films, effects and interfaces also without it
- Pictures of a folder that nothing opens, or that a copy cut short, are left out and named. One a manifest names stops its comparison, a missing one too
- Exposures a camera took as a row count as one picture, the metered one, with `pieces` as well

[COMMANDS]:
- `mahak shots MEDIUM` lists the standard views as capture entries
- `mahak draw SUBJECT --width 0.02 0.3 --light raking` draws a design or map set for its maker, and `--view sheet hand loupe` as a study shows it
- `mahak capture SHOOT` on a Mac solves and draws an event or a film look stated in SI units, and writes clips with their manifest into a folder for each take. `pieces` in a take gives as many clips with random draws of their own, each a sample
- `mahak` alone lists the latest grade of each subject and what the scale of each judge is worth

### [06.1]-[ROUNDS]

A round is a list of comparisons run as one study:

```bash
mahak rounds/stone --plan                                  # what is read, drawn, asked and missing
mahak rounds/stone --judge claude gemini --study stone-1   # evening
mahak --study stone-1                                      # goes on where the last run stopped
mahak --study stone-1 --judge claude reader:gpt-6.3-astra  # with another panel
```

- Comparisons fail apart. One that cannot go on says in one line what stopped it and what to type once that is mended, while the others reach their grade
- Drawing machines that die are asked again for the pictures they left. A judge out of quota or without credentials is asked nothing more in that run, and the grade says how many of its questions are left
- Later runs draw, measure and ask what is missing alone. Rows added to the list join, and a mended photograph brings its row back
- Without `--study` the same candidates and reference come back to the same study, whose name is printed at the start
- Candidates typed with `--study` state anew what it compares. Without them, each option typed takes the place of the one the study holds

Studies lie in `studies/<name>` of the state folder:

```text
stone-1/
├── study.json           # candidates and settings
├── comparisons/         # account of each comparison, with the defects a grade marks
├── pictures/            # what judges were shown
├── answers/             # what each judge answered
├── judges/              # questions for judges who answer by hand
└── grades.jsonl         # grades given so far, with the judge scales behind them
```

- The folder opens on another machine: copy or zip it, then run `mahak --study FOLDER` there. What is answered needs no credentials, so whoever is handed a finished study reads the same grade
- Comparisons are known by their pictures, by what is stated of them and by their settings. Paths and names play no part, so answers hold wherever the pictures lie. A name counts where the same one stands on both sides or on several pieces, as it decides what stands beside what
- Where the photographs or the native library are missing, a study goes on from the pictures it holds. A judge's closer look needs the originals
- Paths below the home folder are kept from there, so a list at the same place on both machines needs no second typing
- A study keeps the material library it was drawn by in the cache folder and goes on by it, whatever is built later. A typed `--source` takes its place, and `MAHAK_SOURCE` only where a study has none. Pictures and answers hold while the library, the design, its pictures and the stated conditions stay the same
- Once the cache folder was cleaned, a study needs `--source` with the same library to draw more, or another to be drawn anew
- Drawn views and developed photographs lie in the cache folder. Cleaning it costs drawing time and no answer
- Grades are added to `grades.jsonl` in the state folder, or to the file of `--record`, and to the one in the study. Judge scales are read from all of them

### [06.2]-[MANIFESTS]

Print designs hold the picture and the print it becomes. Lengths are in meters.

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

- `picture` names a file beside the design, or `title/file` in the `--library`. `width` is its printed width and `corner` its top left on the sheet, which cover the sheet and center when left out. `"role": "artwork"` gives plates drawn by hand
- `print` takes the words of the print library's own documents, `graphics/imaging/print/*.json` under `--source`. `base` names a print it holds, such as `offset`, `engraving` or `woodblock`
- Parts are `process` with its stock, `plates`, `head` for an inkjet, `lamp`, `light` and `sheet`. Values stated change what the print has, and a `base` inside a part starts that part anew. `sheet.paper.size` is always stated
- Plates go by name (`black`) or by place (`[0]`), in print order with the first ink lowest. `null` takes one out, and a list in place of the names states all of them
- `impression` counts the sheets of the run printed before this one. Each lands off register, takes the ink and shows its fibers in its own way, while folds, tears and pins stay where they were made. A press with `wear` prints from worn plates after some hundreds
- `on` holds the design of the sheet this one lies on, which shows wherever it is torn or cut away
- `back` holds the design of what is printed on the other side, on the same paper. It shows through thin paper, in light from behind and on a corner turned up
- `"contact": 0` in `sheet.paper` hangs the sheet free, so light behind it passes through
- Misspelled names and values outside their limits are refused before anything is drawn

A capture manifest describes one subject. Paths are relative to the manifest. Each capture can name a `view`, `light`, `channel` or `setting` when known. Lengths are in meters and angles in degrees, apart from those in a `rig`. A `width` is a number or a length between two pixels, `{"ends": [[812, 1040], [3120, 1052]], "meters": 0.3}`. Origins give the top-left material coordinates where known, and a drawn print looks at the same spot. A capture that names a view and leaves out `form` or `elevation` has those of the view. Pictures of one view and light without a `place` count up in their order. A missing width stays missing.

Source files already use the intended display transform. Straight alpha is shown over neutral gray. Supply separately composited references to compare different backgrounds.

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

`provenance` is optional. Its `route` can identify a direct `photograph` or `scan`, a `render`, native `cpu` or `gpu` output, or a reopened file (`exchange`). The record keeps the producer, revision, specimen, input, renderer and output transform where known. A picture of unknown origin counts as made.

### [06.3]-[BLIND]

Each question goes to a judge that has seen nothing before it, and holds one matter with the few pictures it needs:
1. Recognition: one plain still of each side, each alone. The judge says what it sees, names the substance and points at the place it would look at closer
2. Preference: one pair at a time. The judge says what shows on each side, which side it wants, which side is real and how soon it could tell. The same pair with its sides swapped is another question
3. Ratings: one view in one light at a time, a whole with four crops of it. The judge rates both anonymous sides. It cites a picture, says what shows there, marks each defect with its place and severity, and gives the grade last. Null means the pictures do not show the attribute, and it is an answer
4. One of these questions comes back with its sides exchanged, which shows how far the judge moves on the same pictures
5. Places a model pointed at in a reduced whole come back at full size on both sides, once all else is answered
6. Diagnosis: once every blind answer is in, the judge sees up to five of its own marks at full size, with the sides named and the reference beside them. It returns those the reference bears out, with likely causes, and adds what it only sees now

Two control pairs show the reference beside a spoiled copy, once on either side. A judge who always picks left misses one. Comparisons with a direct recording also include two pairs that show only real pictures.

Clips reach every judge as stills in order: five moments spread over the clip, then three runs of five adjacent frames in crops at full size. Gemini also takes video, but reads one frame a second at no more than an eighth of the detail, so it gets the stills as well.

### [06.4]-[JUDGES]

`--judge NAME[:MODEL]` names a judge and can be repeated. Mahak asks three models itself, over their own services, so the judge gets the pictures as they are and nothing about the maker or the machine:

| [INDEX] | [NAME]   | [MODEL]           | [CREDENTIALS]                                 | [BASE_ADDRESS]           |
| :-----: | :------- | :---------------- | :-------------------------------------------- | :----------------------- |
|  [01]   | `claude` | `claude-opus-5-6` | `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` | `ANTHROPIC_BASE_URL`     |
|  [02]   | `gpt`    | `gpt-6.3-astra`   | `OPENAI_API_KEY`                              | `OPENAI_BASE_URL`        |
|  [03]   | `gemini` | `gemini-4-carbon` | `GEMINI_API_KEY` or `GOOGLE_API_KEY`          | `GOOGLE_GEMINI_BASE_URL` |

Nobody is asked without `--judge`. The run then says how many questions and pictures each available judge would get, and `mahak --study NAME --judge NAME` has it judged. `MAHAK_JUDGE` holds a default of your own, its names apart by spaces.

A study keeps the judges it was opened with, whatever `MAHAK_JUDGE` names. Judges typed beside its name take their place, and answers already given stay. A judge asked with a model of your choice (`gemini:gemini-4-neon`) goes by the name of that model, so two models of one service can sit side by side. Set a base address to reach a service through another host.

Any other name is a person or an outside agent, who answers by hand in the folder `judges/<name>` of the study:
- People open `questions.html` in any browser. It asks one question after another, takes a defect drawn on the picture and keeps every draft, so a judge can stop and go on another day
- Phones open no pictures beside a page they were sent. Serve the folder with `python -m http.server --directory judges/reader` and open its address on the phone
- `Save answers` writes `answers.json`. Put it beside the page, or have the judge send it back and put it there
- Agents answer the numbered folders, each by a fresh session. A folder holds the pictures, `question.txt` and `schema.json`, and takes `answer.json`
- Name an agent with its model (`reader:gpt-6.3-astra`). A name without a model is a person
- Give the judge a copy of that folder and nothing else, as the path of a study names its subject. The folder names no subject, no side and no other judge, and serves every comparison of the study
- Folders of questions stay while a run goes on. Those nobody asks any more and nobody answered go once a run has reached every comparison

The next run of `mahak --study NAME` reads the answers. One out of form is refused by its file and field, stays open and says so on the page. Once the blind questions of every comparison are answered, the folder holds the diagnosis, as it names the sides. The grade stands without it.

Models are paid by the picture. A run states the questions and pictures each judge still has to answer before it asks, and each judgment keeps the tokens it took. Answers belong to the judge, its model, the question and the exact pictures, so a photograph added later asks nobody twice, and forty samples beside one floor ask about the floor once.

### [06.5]-[DECISION]

- Score each attribute using the weaker of two blind judges or the lower middle of a larger set. The lowest supported view counts for each judge. With two judges, disagreement over half a point below 9, or any disagreement at 9 and above, leaves the attribute provisional
- Require two independent judges for materials, scenes and film, and three for effects, prints, patterns and interfaces. Both sides need matched pictures that settle all ten attributes
- Beside the real thing, a study shows up to 8 pairs, and passes when most independent samples cannot be told from it at 95 percent confidence (5 of 5, 7 of 8)
- Beside a map set, render or unknown reference, the candidate needs 16 independent pairs and at least 75% preference across the judges. The grade also counts how often the opponent was wanted and how often neither, which tells a tie from a loss
- At least two judges must recognize the authentic reference before a majority calling the candidate a different substance can cap it at 3. Correct discrimination of an authentic reference in three quarters of original comparisons caps a grade at 6 if immediate or 8 after a look. A cap cannot pass

[WHO_COUNTS]:
- Judges are dropped for a spoiled copy they missed or a real picture they called made. If all of them doubt the same real picture, the picture is at fault and they stay
- Answers about the thing under study drop nobody. A judge who cannot tell two things apart may follow one side, so a pair counts as told or wanted only when the judge says so both ways round
- Names on one model are one judge, and the first of them counts. Both the model a judge was named with and the one that says it answered are compared
- Judges with a settled scale for the medium decide alone once there are enough of them. Until then every judge without a mistake counts, and the grade stays provisional
- Judges who have answered a part of their questions do not count yet

[ASKED_AGAIN]:
- Another study of the same two things that ended below 9.5 keeps this one from passing, and so does this one with another `--seed`. Resume that study, or change the thing
- Judges who counted in a study stay in it under their name and model, however often it runs without them. A grade without one of them names who is gone and cannot pass

Each share comes with its one-sided 95% lower confidence bound over independent samples. Eight crops of one photograph still count as one specimen, however many judges see them. The likeness decision uses the lower bound. The preference decision uses the observed share across the 16 pairs. Smaller studies report their results and stay provisional when they lack enough independent samples.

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

- Each defect opens as one picture: its place at full size with a ring around it, and the same place of the reference to its right. Where the photograph was gone before it was made, the place in the file is named alone
- `seen blind by` names the judges who marked the place before the sides were named. A place nobody marked reads `first named after the reveal`
- Blind marks reach the maker at once. After the diagnosis, the marks the reference bore out take their place, with causes, and the record lists the others
- `at least` is the least share of all such specimens the count proves
- Records hold provenance, file identity, the ratings of both sides, the counts, any cap and what the answers cost. Studies keep the pictures, and every answer with its question and the part of the evidence behind each neutral picture name

## [07]-[STATES]

- `unusable`: the drawing itself failed, with values that are not finite or a black or flat surface. It has no number
- `capped`: strangers told it at once, told it after a look, or called it another substance. The number stops at what that leaves
- `provisional`: something is missing, open or unproven. The number stands with a line for each thing it `still needs`
- `open`: something a judge can still add, such as causes, that changes neither the number nor the verdict

A malformed input is refused before anything is judged, and so is a picture a manifest names that nothing opens.

When the reference is a map set, inspect whether apparent relief comes from a displaced surface, normals or shading already in the color. Compare closer views only at native sampling density. A sparse sequence can expose a defect. When both clips give their cadence, a slower candidate leaves Motion open.

## [08]-[MEASURES]

Eleven measures of `appearance` together agree with a blind eye ranking in 72 percent of 581 pairs, single ones in 55 to 68. Coin tosses agree in 50. Numbers therefore find faults and never pass a thing.

| [INDEX] | [PROGRAM_DECIDES]                         | [EYE_ALONE_DECIDES]                   |
| :-----: | :---------------------------------------- | :------------------------------------ |
|  [01]   | Void causes 01, 04, 05 and 06             | Subject is what its name says         |
|  [02]   | Albedo, energy and limits of controls     | Hues belong together                  |
|  [03]   | Mean color with distance, flicker         | Motion feels like the real thing      |
|  [04]   | Repeats closer than the picture is wide   | A mark is known again in another form |
|  [05]   | Gloss or height borrowed from color       | Highlight belongs to the shape        |
|  [06]   | Octaves without contrast                  | New detail is structure and not noise |
|  [07]   | Crops, pairs, side answers, overall grade | Places, causes, story, beauty         |

What each tool gives today:
- `scene.py`: values not finite, outside limits, black or flat, mean color at 0.25, 1 and 4 mm a texel (limit 0.03) and flicker (limit 0.01)
- `analysis/texture.py` of `rasm-rasters`: twelve measures, each over what tells two crops of the reference apart

The finest detail a comparison can show depends on the pixels in the reference and the scale of the view.

## [09]-[MEDIA]

All media share the ten attributes, the scale and the rule for the overall grade. `rubric/media.py` states what each attribute means in each medium, and a judge reads it with the question.

- Scenes are graded as film for the frame and as material for each thing the camera can reach. The lower overall grade counts
- A reference can be a filmed effect, a frame from a film stock, a scanned print or a working interface. The pictures determine which attributes each shows.

## [10]-[CALIBRATION]

Calibration establishes what a judge’s 9.5 means for a medium. It is separate from choosing a reference for a study. A commercial set can carry the full grade with judges already calibrated for that medium.

A calibration series pairs an untouched part of a photograph or direct scan with another part of the same original. Successive versions of the second part lose a known amount of one quality, such as relief, gloss or fine detail. The judge sees the versions blind. Each manifest names the untouched reference and records the loss and the affected attributes in `anchor`. The `difference` is in just noticeable differences. For ColorVideoVDP on `standard_fhd` the conversion from quality `Q` is `3.19 · (10 − Q)^1.01`.

```json
{
  "reference": "limestone-king/reference.json",
  "anchor": {
    "original": "Relief of a King (1920.1979)",
    "loss": "relief",
    "amount": "23% of the shading between 0.2 mm and 24 mm flattened",
    "difference": 4.46,
    "attributes": ["R"]
  }
}
```

Both keys sit beside `name`, `medium`, `provenance` and `captures`. Run `mahak calibration/material/*.json --study calibration-material --judge claude`. Mahak without words then lists the scale of each judge in each medium. A scale is settled when three counts over the originals each show a majority:

| [INDEX] | [COUNT]                                                   | [FAILS_WHEN]                                       |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------- |
|  [01]   | Untouched originals given 9.5 or more                     | The judge holds the top back from originals |
|  [02]   | Plain losses, 4 differences or more, kept below 9.5       | The judge gives the top to a loss most people see  |
|  [03]   | Steps at least 1 difference apart, in order of their size | The judge's numbers do not follow the loss         |

- Scores are never corrected by a judge's bias. A harsh judge fails the first count and a mild one the second, so 9.5 means the same from every judge that remains
- Five originals can settle a scale if none fails. A judge also needs calibration on every attribute it scores in the study
- The spread of a judge between originals gives the margin of each grade. With ten originals, two judges with a spread of 0.3 tell 9.5 from 9.0, and a spread of 0.4 takes three
- For a direct photograph or scan, the judge’s rating of the hidden original must fall within its settled range. Every study repeats a question. A shift of more than one point on the same pictures keeps the result provisional
- Scales belong to one judge on one model, and to one wording. A new model, or any change to the text judges read, starts again. Someone who answers in a folder sees the pictures through their own tool, so `reader:gpt-6.3-astra` does not take the scale of `gpt-6.3-astra`. Keep one name for each judge from calibration into the rounds
- Studies of an original count once their judge has answered every question. The same `--study` asks for the rest
- Pictures a judge was settled on never count for a study that shows any part of the same piece. A piece is known by the address of its page or file, or by its number in a collection (`1944.473`), so state one in `specimen` or `input`
- Calibration can follow the first round. Answers are kept, so the same `--study` settles its grade later without asking anyone twice

The vision model was fitted to compressed photographs up to 2.5 differences and follows people less closely above that. It compares a step with its own original, while a judge sees another part of the photograph. Plain losses therefore start at 4, where people see them clearly.

## [11]-[SOURCES]

What rests on published work:
- ColorVideoVDP follows people's scores of nearly lossless pictures with a correlation of 0.96, among the best metrics tested: [Mohammadi et al. 2025](https://arxiv.org/abs/2509.13150). Mapping to just noticeable differences, and 4 as clearly visible: [JPEG AIC2026](https://arxiv.org/abs/2607.22783)
- Viewers differ by a bias and by how much they scatter, and a hidden untouched reference shows both: [ITU-T P.910](https://www.itu.int/rec/T-REC-P.910), [Li et al. 2020](https://arxiv.org/abs/2004.02067)
- Forced choice between two pictures has the smallest variance of four rating methods and is the easiest for observers: [Mantiuk et al. 2012](https://www.cl.cam.ac.uk/~rkm38/pdfs/mantiuk12cfms.pdf)
- Judges can hold to a side. Two small vision models kept 74 and 54 percent of answers in place after a shift: [VisionQ](https://arxiv.org/abs/2610.00666)
- Pictures a judge does not need move its answer. One more picture changed 9 to 42 percent of the labels of 13 models: [Irrelevant context](https://arxiv.org/abs/2609.37863)
- Models place an answer better among others than on a scale: [VLM Judges Can Rank but Cannot Score](https://arxiv.org/abs/2604.25235)
- Named criteria and a reference in view raised agreement of a model judge with people from 0.532 to 0.557 (Kendall τ): [PixelBench](https://arxiv.org/abs/2611.20628)
- Best tested vision model matched materials at 0.77 against 0.80 for people, and lost most when the shape changed: [AppCon-Bench](https://arxiv.org/abs/2611.27453)
- Smooth real blocks were taken for photographs in 39 percent of answers, rough ones in 71. Sharp shadows also read as false: [Rademacher et al. 2001](http://cutrell.org/papers/EGRW2001-Rademacher-final_version.pdf)

What rests on abstracts and summaries, to be read before it carries more weight:
- Highlights apart from shading and relief lose their gloss: [Marlow, Kim and Anderson 2011](https://jov.arvojournals.org/article.aspx?articleid=2121157)
- Statistics of Portilla and Simoncelli do not hold all that people see in a texture: [Balas 2006](https://www.researchgate.net/publication/7779417_Texture_synthesis_and_perception_Using_computational_models_to_study_texture_representations_in_the_human_visual_system)
- `DISTS` accepts another sample of one texture, most other measures punish it: [Ding et al. 2020](https://arxiv.org/abs/2004.07728)
- People share taste more for natural scenes than for buildings and art: [Vessel et al. 2018](https://www.sciencedirect.com/science/article/abs/pii/S0010027718301616)
- Substance checks base color between sRGB 30 or 50 and 240, metals from 180: [Adobe](https://experienceleague.adobe.com/en/docs/substance-3d-designer/using/substance-graphs/nodes-reference-for-substance-graphs/node-library/material-filters/pbr-utilities/pbr-basecolor-metallic-validate)
