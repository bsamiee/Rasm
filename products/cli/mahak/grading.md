# [GRADING]

Materials, patterns, prints, films, effects, scenes and interfaces use the same ten values. The evidence depends on the medium.

Rules above all others:
- Top of the scale is what the best photograph of the real thing shows, and a picture people want
- A scan can be the strongest available opponent. Its physical scale, resolution, lighting and relief determine what it can support
- Inspect each whole and crop at native resolution. Read adjacent frames in timestamp order. Consecutive batches share a boundary frame
- Eyes grade and numbers assist. No number passes a thing, and a number can stop one
- Makers never grade their own work

## [01]-[RESULT]

```text
overall     = min(mean of the ten values, lowest value + 1), cut to one decimal
world class = overall 9.5 or more, no value below 9.3, both judges agree, blind pairs passed
```

- Values have no weights. Ten equal values and a lowest limit stop a strong value from paying for a weak one
- `lowest value + 1` holds because a viewer believes a picture no longer than its worst place
- One 9.3 needs one 10 beside eight 9.5 to pass
- Every value needs enough evidence and independent ratings for a complete grade. Judges abstain where the pictures do not show the value
- Grades with a required view missing are marked `provisional` and cannot pass
- Cost per frame stands beside the grade and never moves it

## [02]-[SCALE]

A place is a spot in a picture that tells the made thing from the real one. Its size comes from the moment a judge finds it:

The brief lists the three sizes of a place with the moment each is found.

The brief lists the grades from 10 to 1. The size of a convincing visible defect helps the judge choose the grade before attribution. A later diagnostic annotation cannot change the blind rating.

- Half steps are allowed below 9. From 9 upward only `9`, `9.3`, `9.5` and `10` exist
- Same place counts under one value, the one that owns its cause, once in each view it shows in
- Diagnostics name the displayed picture, position and size in pixels. The ledger adds source pixels and physical size when the frame supplies the conversion
- Judges in doubt between two grades take the lower one and name the place

## [03]-[VALUES]

The brief lists the ten values by key with the question each answers.

Boundaries between values:
- Wrong hue is Color. Right hue in a wrong place is Formation
- Missing small shapes are Detail. Wrong form of shapes that exist is Relief
- Uneven gloss that is missing is Shine. Gloss that ignores wear is History
- Equal units are Variety. Equal spacing that a real process gives is right, and no place
- Dirt in the wrong spot is History. Crystals, grain, weave and joints in the wrong spot are Formation

Every measured value below compares ours with a photograph or scan of the same subject. A difference is small when it stays under the difference between two photographs of that subject. Measure the two photographs first.

### [03.1]-[COLOR]

Views: `maps`, `arm` in overcast and sun, `hand`.

Eye checks:
- Main hue and lightness beside the photograph on one gray background
- Hues inside one unit. Real brick, wood, stone and rust hold several related hues in every square centimeter
- Shadows, dark parts and grays keep a hue. Whites are not paper white

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Right main hue in one or two flat inks. Units differ by a brightness step, darks are black or gray      |
|    8    | Right palette and shares. Hue inside units is thin, or one hue is too strong in several views           |
|    9    | Palette, shares and hue inside units match. One patch at 1:1 is too pure, too gray or too even          |
|   9.3   | Same, with two small patches that need the photograph beside them to be seen                            |
|   9.5   | One small patch in one view                                                                             |
|   10    | Pigment looks mixed by nature at every size. No judge names a wrong color                               |

Measured:
- Quantile distance: `rms(Q_ours − Q_photo) / 0.02` over 9 quantiles each of OKLab `L`, `a`, `b`, in just visible steps
- Hue spread: `det(cov(a, b))^(1/4)` in OKLab units. Brick scans have a median of 0.009, rust 0.010, granite and wood 0.005
- Diffuse albedo in linear Rec.709: 0.02 to 0.95. Snow alone reaches the top, soot and charcoal the bottom

Fooled by:
- Shade baked into base color, tone curves that pull saturated hues to pale, warm lamps, more saturation in place of more hues

### [03.2]-[RELIEF]

Views: `grazing`, `hand` in raking light, `body` for the outline, `maps`.

Eye checks:
- Shadow lengths against part sizes, and the outline of the body at its edge
- Edge forms: broken, rounded, crumbled or cut, as the process leaves them
- Joints, pits and threads with depth, floor and wall, never a line painted dark
- Relief at three sizes at once: unit, part of a unit, grain

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | One size of relief, embossed or melted. Faces are flat, edges share one rounding                        |
|    8    | Right depth and two sizes of relief. Edges or hollows are too soft, too even or too clean               |
|    9    | Three sizes, true edges and floors. One form at 1:1 is wrong (a pit without a wall)                     |
|   9.3   | Same, with two small wrong forms found under raking light                                               |
|   9.5   | One small wrong form in one view                                                                        |
|   10    | Hand would know the substance. Raking light finds true form everywhere                                  |

Measured:
- Span in meters between the 0.2 and 99.8 percent heights
- Slope per octave: `2π√2 · σ(h_λ) / λ`, meters per meter, compared as `mean |log2((s_ours + 0.02) / (s_photo + 0.02))|`
- Form per octave: sparsity `mean|h| / σ` and lean `tanh(mean((h / σ)³))`. A changed sign is relief upside down

Fooled by:
- Dark lines drawn in color, occlusion baked in color, normal maps without height, exaggerated depth that looks rich from the front
- Height pictures stretched to black and white, which show form and hide a depth of nearly zero

### [03.3]-[SHINE]

Views: `body` in studio light, `grazing` with a lamp mirrored in it, `sweep`, `maps`.

Eye checks:
- Highlight shape, width and falloff. Metals, lacquer and polished stone have a sharp core in a wide glow
- Highlights sit on relief and turn with it. Highlights apart from the shapes read as white paint
- Gloss varies where polish, pores, wear, oil or grain vary
- Brushed, woven and grained things stretch their highlight across the lay

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | One gloss everywhere, right on average. Plastic or chalk in a mirrored lamp                             |
|    8    | Right lobe and right differences between substances. Gloss inside one substance is too even             |
|    9    | Gloss varies for its own causes. One area at 1:1 answers the lamp wrongly                               |
|   9.3   | Same, with two small wrong areas that show while the lamp moves                                         |
|   9.5   | One small wrong area in one view                                                                        |
|   10    | Moving lamp reveals polish, grain and wear that no still picture showed                                 |

Measured:
- Roughness quantile distance: `rms(Q_ours − Q_ref) / 0.04`, against a set with measured gloss alone
- Borrowed share: part of roughness variance explained by color, `R²` over 256 color bins. Above 0.5 the gloss is color recolored
- Energy: white furnace returns no more light than it gets, at every roughness and angle

Fooled by:
- Scans. Gloss of most scans is color turned over, with correlations of 0.9 and more, so scans never set this grade
- Uniform studio light, which hides a wrong lobe, and noise in roughness that sparkles without a cause

### [03.4]-[LIGHT_WITHIN]

Views: `body` with light behind, `hand` in raking light, `grazing`.

Eye checks:
- Marble, wax, skin, jade, leaves, paper, milk glass: light bleeds over shadow edges and thin parts glow in the body's hue
- Glass, water, resin: thickness deepens color, and what lies behind bends
- Cloth, felt, moss, dust: fibers catch light at the outline
- Oxide, lacquer, varnish, oil, wet skin: a layer lies over the body, tints it and has its own highlight
- Brick, concrete, bare metal: light stops. Hollows darken and take color from their neighbors, nothing glows

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Light stops at the skin, or a glow lies over everything. Substance reads as painted plaster             |
|    8    | Right kind of body and layer. Depth or tint is off by eye in several views                              |
|    9    | Depth, tint and edge glow are right. One thin or thick part behaves wrongly                             |
|   9.3   | Same, with two small parts that need the light behind them to be seen                                   |
|   9.5   | One small wrong part in one view                                                                        |
|   10    | Thickness can be read from the light alone                                                              |

Measured:
- Bleed: distance in millimeters over which light falls to `1/e` past a sharp shadow edge, per color band
- Transmission: `T = exp(−σ_t · d)` per band, `d` in meters, against measured extinction
- Edge glow: luminance at 75° over luminance at 0°, for fibers and dust

Fooled by:
- Raised emission, blurred color in place of scattered light, fog over a hard body, a coat with no thickness at edges

### [03.5]-[FORMATION]

Views: `arm`, `hand`, `lens`, `maps`.

Eye checks:
- Order of events. Later cracks end on older ones, veins offset each other, one thread passes under another
- Contacts. Grains grow into each other, mortar presses against brick, rust starts at a drip or scratch
- One event in all maps. A rust pit is lower, rougher, darker and has its own rim
- Grain, veins and rings stop at the edge of their unit

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Right parts in a plausible layout. Parts are cut-outs laid side by side, stains are clouds              |
|    8    | Causes can be named for most parts. Some contacts are hard edges or the maps disagree                   |
|    9    | Every part has a cause. One contact or order of events is wrong at 1:1                                  |
|   9.3   | Same, with two small wrong contacts                                                                     |
|   9.5   | One small wrong contact in one view                                                                     |
|   10    | Specialist of the trade explains how it was made from the picture alone                                 |

Measured:
- Agreement per octave: correlation of lightness with height and with roughness, ours minus photograph
- Edges per octave: sparsity, lean and persistence of lightness, which part crisp structure from tinted noise
- Direction per octave: doubled-angle moment of the gradient, length 0 for none and 1 for one direction

Fooled by:
- One noise used as a mask for every map. Maps agree perfectly and no event stands behind them

### [03.6]-[VARIETY]

Views: `wall`, `kin`, `arm`.

Eye checks:
- Sizes, tones and forms spread as in the real thing: many small, few large, rare extremes
- No unit, chip, crack or stain appears twice, in one picture or between seeds
- Crowded and empty areas. Even strewing is a pattern of its own
- Restraint. New machine-made things are nearly equal, and that is right

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Units differ in tone. Their form, marks and spacing are one recipe                                      |
|    8    | Spread is right for size, tone and form. One mark is known again on a second look                       |
|    9    | No repeat on `wall`. One kind of part varies too little or too much at 1:1                              |
|   9.3   | Same, with two small kin found between seeds                                                            |
|   9.5   | One small pair of kin                                                                                   |
|   10    | Every seed looks picked from another place of one real wall                                             |

Measured:
- Repetition: highest autocorrelation peak of a lightness octave farther than 16 texels, over its peak at 0
- Spread of units: `σ / μ` of size, tone and tilt, and the ratio of the 90th to the 10th percentile

Fooled by:
- Random tint per unit over one form, noise so strong that no unit is normal, four seeds that share one layout

### [03.7]-[DETAIL]

Views: `arm`, `hand`, `lens`, `pore`, and bakes at 2K, 4K and 8K at 1:1 texels.

Eye checks:
- 10 cm across shows parts of a unit, 1 cm grains and fibers, 1 mm pores, crystals, scratches and dust
- Each step shows structure the step before could not hold, with its own form and cause
- Sharp where the real thing breaks, cleaves or is cut, soft where it wears, melts or is spun

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | New structure at 10 cm. At 1 cm blur, smooth paint or the same noise again                              |
|    8    | True structure at 10 cm and 1 cm. 1 mm is soft, or one substance goes blank                             |
|    9    | True at all three. One substance or edge is thin of detail in one view                                  |
|   9.3   | Same, with two small thin patches                                                                       |
|   9.5   | One small thin patch in one view                                                                        |
|   10    | Every step closer rewards the viewer, as a macro lens does on the real thing                            |

Measured:
- Contrast per octave: `σ(L_λ)` in OKLab `L`, visible from 0.01, compared as `mean |log2((σ_ours + 0.01) / (σ_photo + 0.01))|`
- Sharpness: `σ` of the band from 1/4 to 1/2 cycle per texel over the band below it. Median of scans is 0.8, below 0.35 is blur
- Texels per centimeter of a reference: `pixels · 0.01 / width in meters`. A 4K scan of a 2.5 m wall holds 16

Fooled by:
- Noise. Grain added to a blurred picture raises every number here and shows nothing new
- Our own sharpness. Computed pictures measure sharper than scans while they look worse
- Enlarged references, which make ours look rich beside blur

### [03.8]-[MOTION]

Views: `walk`, `sweep`, `wall` beside `arm`.

Eye checks:
- Color, contrast and gloss stay one material from 4 m to 10 cm
- No shimmer, crawl, popping, swimming, moiré or seam while the camera moves
- Highlights travel as over a real body, flakes and crystals flash and go dark

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Near and far look like two materials, or edges shimmer through the walk                                 |
|    8    | One material at all distances. Shimmer or a jump shows in a part of the walk                            |
|    9    | Steady. One frame range has a visible change at 1:1                                                     |
|   9.3   | Same, with two small changes found by stepping frames                                                   |
|   9.5   | One small change found by stepping frames                                                               |
|   10    | Film of the real thing, light and distance included                                                     |

Measured:
- Mean color drift between texels of 0.25, 1 and 4 mm: `max|μ_a − μ_b| / μ`, at most 0.03
- Gloss with distance: `r_far⁴ = mean(r_near⁴) + hidden slope variance`
- Flicker: `σ` of one pixel's OKLab `L` over 16 shifts of a sixteenth pixel along the path, visible from 0.01

Fooled by:
- Blur over time that hides shimmer and detail together, stills chosen from a bad sequence, a camera that moves too fast to see

### [03.9]-[HISTORY]

Views: `arm`, `hand`, `grazing`, `sweep`.

Eye checks:
- Making: tool marks, mold seams, lay, saw, trowel, loom, press
- Use: polish on high places, dirt in hollows, chips at edges, prints near grips, runs below a source
- New things: a few specks, wiping arcs, a knock. A thing nothing ever touched is a render
- Amount fits the stated age, and traces sit in causal order

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | One kind of trace laid evenly, or a mask of dirt that ignores the relief                                |
|    8    | Making and use both show, at the right places. One trace is stamped or too even                         |
|    9    | Traces of several ages lie over each other rightly. One trace has no source at 1:1                      |
|   9.3   | Same, with two small traces without a source                                                            |
|   9.5   | One small trace without a source                                                                        |
|   10    | Picture tells where the thing stood, what it was used for and for how long                              |

Measured:
- Wear against exposure: correlation of the wear map with curvature and height, of the dirt map with occlusion
- No number tells a right story from a wrong one, so the eye decides

Fooled by:
- Grunge overlays, edge wear on every edge, damage in color without height, drama in place of age

### [03.10]-[BEAUTY]

Views: every view, `wall` and `body` first.

Five checks, each a possible place:
- Color: one main hue with near neighbors and a small counter color. Grays lean warm or cool
- Light: deep shadow that holds detail, highlight that holds color, and a full path between them that shows form
- Order: one thing is read first, then a second, then a third. Quiet areas lie beside busy ones
- Rhythm: spacing is neither ruled nor scattered. Sizes answer each other
- No digital look: even sharpness, plastic sheen, even noise, ruled edges, gray shadows, neon hues, halos, stamps, clouds

| [GRADE] | [PICTURE]                                                                                               |
| :-----: | :------------------------------------------------------------------------------------------------------ |
|    5    | Correct and dull. Even light, even detail, nobody stops at it                                           |
|    8    | Four checks hold. Picture is pleasant, the photograph is wanted first                                   |
|    9    | All five hold. One area at 1:1 has the digital look                                                     |
|   9.3   | Same, with two small areas                                                                              |
|   9.5   | One small area. Ours is wanted in 6 or more of 16 blind pairs with the best photograph                  |
|   10    | Ours is wanted in 8 or more of 16. People ask where it can be bought or who took it                     |

Measured:
- Share of blind pairs in which judges want ours for their own wall, screen or building
- Tone range of the lit view: 2nd to 98th percentile of OKLab `L`, beside the photograph

Fooled by:
- Drama: strong contrast, glow, vignettes, shallow focus, saturated light. Judge beauty in overcast light first
- Spectral slopes and entropy. Values near those of natural scenes do not make a picture beautiful

## [04]-[VIEWS]

Ours and the reference stand in one scene: same width, camera, light, exposure, tone curve and pixel count.

The brief lists the eleven views with what each spans, its camera, its lights, the values it grades first and the pixels of its stills.

- Things smaller than a view are shown at their largest real size: a curtain, a slab, a door
- `body` takes the form the substance has in life: draped cloth, a turned bowl, a pipe, a tile with its edge
- Scale bar and stated width stand beside each picture, outside the crop

Pictures and crops:
- Stills are 3840 × 3840 pixels. `pore` may be 1920 × 1920, as light resolves nothing finer
- 1:1 means one picture pixel for one pixel of the judge's image. No picture is reduced or enlarged after rendering
- Judges get at least five crops of 960 × 960 per still: four at places drawn by seed, one they choose
- A pair joins two equal-sized images at native resolution. A complete material comparison uses crops of at least 960 pixels per side
- Whole stills reduced to 1920 serve the first impression and find large places alone
- Bakes of 1 m at 2048, 4096 and 8192 texels are judged in crops at 1:1 texels, 0.49, 0.24 and 0.12 mm each
- At a distance `d` an eye resolves `0.00029 · d`: 1.2 mm from 4 m, 0.29 mm from 1 m, 0.07 mm from 25 cm

Lights:

The brief lists the five lights with their lux, sky and lamps.

- Gray card of 18 percent reads the same value in every picture. Gray ball and mirror ball stand outside the crop
- Color is judged through the plain sRGB curve. Filmic curves pale strong hues and serve Beauty alone
- Measured skies come from `04.HDRI Assets/00.HDRI Environments` in the owner's library, `Clear Sky` and `Overcast`
- For a pair with a photograph, ours takes the light, camera and width of the photograph
- For a pair with a coarser reference, ours is rendered at its texel size, so both crops are 960 pixels over one width

## [05]-[REFERENCES]

Three kinds, each with its use:
- Photograph: best picture of the real thing at `arm`, `hand`, `lens` and `pore`. It sets 10 for all values it shows
- Opponent: strongest scan, procedural set or film frame there is. Ours must be wanted over it
- Measurement: spectra, gloss, relief and thickness of the substance. It settles Color, Relief, Shine and Light within

Before a thing is graded once, one agent collects them:
- Searches museums, quarries, mills, makers, macro and conservation archives, then every texture library and studio
- Records source, width in meters and pixels per centimeter for each picture
- Takes two photographs of the subject at least, as their difference is the limit for every measured value
- Rejects a photograph with an unknown width for Relief, Detail and Variety. It can still serve Color and Beauty

Known limits of what is on disk:
- Wall and stone sets hold 4096 texels over 2.5 m, 16 per centimeter. A crop of 960 covers 59 cm, and closer is blur
- Fabric sets hold 100 to 160 texels per centimeter. A crop of 960 covers 6 to 9 cm
- No set reaches `lens` or `pore`. Macro photographs serve there
- Gloss of most Poliigon, Textures.com and Poly Haven sets is recolored base color
- Height and normal map that agree below 0.5 give false relief. `scene.py` then draws the set without displacement
- Agreement above 0.5 can still give black halos and floating stones. Look for them before the pair is used

## [06]-[STUDIES]

Run `mahak CANDIDATE --reference OPPONENT` with paths to stills, films, ordered frame folders or capture manifests. A still without physical metadata permits a provisional visual comparison. Add `--kind` to select the rubric explicitly. The producer's manifest can describe the lighting, spans and camera views needed for deeper judgment.

A capture manifest describes one subject. Paths are relative to the manifest. Give the candidate and the reference comparable captures under the same view, light, place, time and setting. Physical widths are in meters. Origins identify the top-left material coordinates where known. Elevation is in degrees. `form` describes the photographed panel or body. The source files should already use the intended display transform. Eight- and sixteen-bit stills are prepared as RGB display images. Straight alpha is shown over neutral gray. Supply separately composited references to compare different backgrounds. Films use FFmpeg and ffprobe installed on the machine running Mahak.

```json
{
  "name": "Yellow sandfaced brick arch",
  "kind": "material",
  "families": ["brick"],
  "provenance": {
    "route": "metal",
    "producer": "material bake and viewport capture",
    "revision": "build revision or artifact identity",
    "specimen": "2.5 m yellow sandfaced arch",
    "input": "arch design, seed, asset identifiers and field settings",
    "renderer": "recorded renderer version",
    "output_transform": "sRGB",
    "settings": {"exposure": "recorded exposure"}
  },
  "captures": [
    {"file": "arch.png", "view": "arm", "light": "overcast", "width": 1.0, "elevation": 90.0, "form": "panel"}
  ]
}
```

Use `photograph` for a direct specimen capture, `scan` for a digitized surface and `metal`, `blender`, `rhino`, `swift` or `exchange` for the corresponding product output. Include the physical specimen or object, source revision, renderer, relevant design and output transform so the record can identify what was assessed. For a scan set read as maps, Mahak records the Cycles presentation separately from its source. The CPU-lowered shader route uses the selected shader source and a Cycles scene. It evaluates pointwise stages. Neighborhood-dependent weathering takes a native capture.

### [06.1]-[BLIND]

1. Each judge first receives unlabelled stills for material recognition.
2. The judge receives equally presented anonymous pairs in shuffled order. Originals contribute to preference, and reference photographs permit discrimination. Exchanged sides and reference controls measure reliability.
3. Each judge independently scores both anonymous sides against the same scale using the evidence for each view. The model cites a neutral picture and a visible observation for each score and abstains where the evidence is insufficient.
4. Once the blind judgments are in, a separate task receives the labelled pictures and locates differences, strengths and likely causes after the blind ratings. Numerical measurements and diagnostic comments are open to the maker after the judgment.

Use `--judges none` to assemble this evidence for independent reviewers. The command prints the path of the private `kit.json`. Its sibling `blind` directory holds the individual tasks with their `question.txt`, derived `schema.json` and neutral images. Give each reviewer the tasks in order. The kit, source paths, earlier answers and side keys stay with the study owner.

A new invocation opens a fresh study by default. Pass `--study NAME` to resume that study. Preparation of unchanged images can be reused across studies. Cached answers are scoped to the study, model, question and exact image bytes. The ledger retains study and source identities alongside the grades.

### [06.2]-[DECISION]

- Score each value using the weaker of two blind judges or the lower middle of a larger set. The lowest supported view counts for each judge. With two judges, disagreement over half a point below 9, or any disagreement at 9 and above, leaves the value provisional
- Require two independent judges for materials, scenes and film, and three for effects, prints, patterns and interfaces. Both sides need comparable evidence for the required views, settings and scales. The ledger lists missing coverage
- A complete study supplies eight distinct original comparisons per judge. Swaps and controls never contribute to the count. Preference must reach three quarters of the original comparisons
- At least two judges must recognize the authentic reference before a majority calling the candidate a different substance can cap it at 3. Correct discrimination of an authentic reference in three quarters of original comparisons caps a grade at 6 if immediate or 8 after a look. A cap cannot pass
- The numerical goal is 9.5 overall and at least 9.3 in each value. A passing study also needs the required calibrated judges, sufficient preference, agreement and complete evidence from one round

### [06.3]-[RETURN]

The ledger records provenance, file identity, the independent ratings of both sides, missing evidence, preference and any cap. The archived kit holds the actual views, anonymous assignments and model answers. Labelled diagnostics record marked crops and source coordinates in the orientation shown by the source image.

```text
value: Relief
place: hand/raking, crop 3, x 412 y 655, 18 mm wide
candidate: joint is a dark line
reference: joint lies 4 mm back, with a sand floor and torn lip above
cause: the color map describes a recess absent from the relief
```

## [07]-[VOID AND OPEN EVIDENCE]

A malformed or unreadable input is refused. A rendered result with unusable numeric fields can be void. A void has no score. An open study can retain supported ratings for the evidence it has. An unresolved reference, missing scale, absent view, insufficient agreement or uncalibrated judge leaves the result open or provisional.

When the reference is a scan, inspect whether apparent relief comes from a displaced surface, normals or shading already in the color. Compare closer views only at native sampling density. A shot sampled sparsely in time can expose a defect, while continuous motion requires a sequence at a known cadence.

## [08]-[MEASURES]

Eleven measures of `appearance` together agree with a blind eye ranking in 72 percent of 581 pairs, single ones in 55 to 68. Coin tosses agree in 50. Numbers therefore find faults and never pass a thing.

| [INDEX] | [PROGRAM_DECIDES]                                | [EYE_ALONE_DECIDES]                               |
| :-----: | :----------------------------------------------- | :------------------------------------------------ |
|  [01]   | Void causes 01, 04, 05 and 06                    | Subject is what its name says                     |
|  [02]   | Albedo, energy and limits of controls            | Hues belong together                              |
|  [03]   | Mean color with distance, flicker                | Motion feels like the real thing                  |
|  [04]   | Repeats closer than the picture is wide          | A mark is known again in another form             |
|  [05]   | Gloss or height borrowed from color              | Highlight belongs to the shape                    |
|  [06]   | Octaves without contrast                         | New detail is structure and not noise             |
|  [07]   | Crops, pairs, side answers, overall grade        | Places, causes, story, beauty                     |

What each tool gives today:
- `scene.py`: values not finite, outside limits, black or flat, mean color at 0.25, 1 and 4 mm a texel (limit 0.03) and flicker (limit 0.01)
- `analysis/texture.py` of `rasm-rasters`: twelve measures, each over what tells two crops of the reference apart
- `close/measure.py`: sharpness, tone, hue spread and roughness spread of the sets, in `close/measured.json`

What is missing: macro photographs with a known width for `lens` and `pore`.

## [09]-[CLASSES]

All classes share the ten values, the scale and the rule for the overall grade. Meanings change:

| [INDEX] | [VALUE]      | [EFFECT]                                   | [FILM]                                          |
| :-----: | :----------- | :----------------------------------------- | :---------------------------------------------- |
|  [01]   | Color        | Heat, density and medium set the hue       | Palette, skin, neutral grays, no clipped hue    |
|  [02]   | Relief       | Volume, edges and layers have form         | Depth, focus and light model the bodies         |
|  [03]   | Shine        | Glints, spray and embers answer the lights | Highlights roll off, halation and flare fit     |
|  [04]   | Light within | Smoke, water and flame scatter and shade   | Air, haze, skin and glass hold light            |
|  [05]   | Formation    | Motion follows forces, wind and source     | Lens, stock and process agree in one frame      |
|  [06]   | Variety      | No sprite, swirl or cycle comes back       | Grain is new in each frame, no two takes alike  |
|  [07]   | Detail       | Large motion breaks into small, at 4K      | Frame holds at 1:1 in 4K, grain has form        |
|  [08]   | Motion       | Speed, weight and life, start to end       | Cadence, blur of the shutter, no crawl          |
|  [09]   | History      | Leaves soot, wetness, dust, ripples behind | Gate weave, dust and fade fit the stated age    |
|  [10]   | Beauty       | Timing and shape one wants to see again    | Frame one would hang                            |

| [INDEX] | [VALUE]      | [PRINT_AND_PATTERN]                        | [INTERFACE]                                     |
| :-----: | :----------- | :----------------------------------------- | :---------------------------------------------- |
|  [01]   | Color        | Inks, overprint and paper white            | Roles, contrast and both appearances            |
|  [02]   | Relief       | Ink film, bite, emboss, paper tooth        | Layers, edges and shadows show what lies above  |
|  [03]   | Shine        | Wet, matte and metal ink on paper          | Glass and glints answer background and pointer  |
|  [04]   | Light within | Ink lets paper through, dot gain           | Blur, tint and thickness bend what lies behind  |
|  [05]   | Formation    | Plates, screen angles, register and press  | State follows input, parts share one physics    |
|  [06]   | Variety      | Dots and strokes differ, motif has no seam | Holds for long text, empty, full and wide       |
|  [07]   | Detail       | Dot form and fiber at 1 cm across          | Pixel sharp at 1×, 2× and 3×, curves clean      |
|  [08]   | Motion       | Tilt, distance and moiré on a screen       | Answers in the next frame, no dropped frame     |
|  [09]   | History      | Wear of plate, set-off, fade and fold      | Pressed, visited, loading and undone show       |
|  [10]   | Beauty       | Sheet one would frame                      | Calm at rest, clear at a glance                 |

Scenes are graded as film for the frame and as material for each thing the camera can reach. The lower overall grade counts.

Set `setting` on each capture to identify its condition. Films use `skin`, `gray-ramp`, `point-light` and `moving-edge`. Effects use `black`, `gray`, `white` and `plate`. Prints use `sheet`, `10cm`, `1cm`, `1mm` and `tilted`, and patterns add `repeat`. Interfaces combine appearance, background and scale, as in `light-plain-1x` or `dark-busy-3x`. Scenes use `camera-path`, `establishing` and `subject`, with distinct `place` numbers for stills.

Each medium has its own views.
- Effects: whole run at 3840 × 2160 and 60 frames, stills at birth, peak and end, crops at 1:1, over black, gray, white and a real plate
- Films: 8 s at 3840 × 2160, frames at 1:1, with skin, a gray ramp, a point lamp in the dark and a moving edge
- Prints: sheet at 30 cm from the eye, 10 cm, 1 cm and 1 mm across, flat, tilted and raking
- Patterns: 3 by 3 repeats on `wall`, then as a print
- Interface: every state at 1×, 2× and 3×, light and dark, over busy and plain ground, at full frame rate
- Scenes: camera path of 10 s, five stills, then `hand` on three things the judge picks

Photograph means a filmed effect, a frame from the camera and stock, a print under a loupe, or the best interface that is in use.

## [10]-[CALIBRATION]

To establish a scale for a particular model and medium, give it separate capture studies of independently assessed anchor specimens. Put the agreed values and their evidence citation in a manifest's `anchor` field. For example, `"anchor": {"source": "independent panel record", "values": {"C": 6.5, "R": 5.0}}`. Only score values the anchor actually demonstrates. The assignment and its settled values remain private.

Record the anchor studies before the consequential comparison. Mahak reads at least three previously assessed specimens with distinct image identities for that model and kind from the same ledger. An absolute error above one point on any settled value disqualifies the judge. The settled values together must cover the ones being scored. The ledger reports calibration bias and error separately. It excludes both current sources from calibration.

[Historical sheets](calibration.md) preserve the older visual study. Its labelled scores supply no live calibration.

## [11]-[SOURCES]

What rests on published work:
- Forced choice between two pictures has the smallest variance of four rating methods and is the easiest for observers: [Mantiuk et al. 2012](https://www.cl.cam.ac.uk/~rkm38/pdfs/mantiuk12cfms.pdf)
- Judges can hold to a side. Two small vision models kept 74 and 54 percent of answers in place after a shift: [VisionQ](https://arxiv.org/abs/2610.00666)
- Named criteria and a reference in view raised agreement of a model judge with people from 0.532 to 0.557 (Kendall τ): [PixelBench](https://arxiv.org/abs/2611.20628)
- Best tested vision model matched materials at 0.77 against 0.80 for people, and lost most when the shape changed: [AppCon-Bench](https://arxiv.org/abs/2611.27453)
- Smooth real blocks were taken for photographs in 39 percent of answers, rough ones in 71. Sharp shadows also read as false: [Rademacher et al. 2001](http://cutrell.org/papers/EGRW2001-Rademacher-final_version.pdf)

What rests on abstracts and summaries, to be read before it carries more weight:
- Highlights apart from shading and relief lose their gloss: [Marlow, Kim and Anderson 2011](https://jov.arvojournals.org/article.aspx?articleid=2121157)
- Statistics of Portilla and Simoncelli do not hold all that people see in a texture: [Balas 2006](https://www.researchgate.net/publication/7779417_Texture_synthesis_and_perception_Using_computational_models_to_study_texture_representations_in_the_human_visual_system)
- `DISTS` accepts another sample of one texture, most other measures punish it: [Ding et al. 2020](https://arxiv.org/abs/2004.07728)
- People share taste more for natural scenes than for buildings and art: [Vessel et al. 2018](https://www.sciencedirect.com/science/article/abs/pii/S0010027718301616)
- Substance checks base color between sRGB 30 or 50 and 240, metals from 180: [Adobe](https://experienceleague.adobe.com/en/docs/substance-3d-designer/using/substance-graphs/nodes-reference-for-substance-graphs/node-library/material-filters/pbr-utilities/pbr-basecolor-metallic-validate)

No studio publishes its review rules for materials in the pages found. Gray ball, mirror ball and color chart in fixed light are common look development practice.
