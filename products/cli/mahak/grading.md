# [GRADING]

Grades of materials, patterns, prints, films, effects, scenes and interface. Ten values, one scale, one procedure for every judge.

Rules above all others:
- Top of the scale is what the best photograph of the real thing shows, and a picture people want
- Downloaded scans are opponents, never the top of the scale. The best of 11 graded reaches 6.0
- Pictures are judged at full size. Thumbnails, reduced sheets and descriptions earn no grade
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
- Every value gets a grade for every thing. Section 09 says what a value means where it seems not to apply
- Grades with a required view missing are marked `provisional` and cannot pass
- Cost per frame stands beside the grade and never moves it

## [02]-[SCALE]

A place is a spot in a picture that tells the made thing from the real one. Its size comes from the moment a judge finds it:

| [PLACE] | [FOUND]                                                                                   |
| :------ | :---------------------------------------------------------------------------------------- |
| Large   | From the whole picture, before any crop is open                                           |
| Medium  | In a crop at 1:1, without enlarging                                                       |
| Small   | After enlarging, after comparing with the photograph, or after hearing which one is ours  |

Count places for one value, then read its grade from the first row that fits:

| [GRADE] | [PLACES]                                                         | [READS_AS]                                       |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------- |
|   10    | None in any view                                                 | Best photograph, or better                       |
|   9.5   | One small, in one view                                           | Real. The place needs a search                   |
|   9.3   | Two small, or one small in several views                         | Real. The place needs a hint                     |
|    9    | Three or more small, or one medium in one view                   | Real until a second look                         |
|    8    | One medium in several views, or several medium                   | Good render, picked out after a look             |
|    7    | One large in one view                                            | Render, right in most views                      |
|    6    | One large in several views                                       | Render, picked out at once                       |
|    5    | Several large. Subject and main form are right                   | Plain render of the right thing                  |
|    4    | Several large, and one main trait of the subject is wrong        | Rough version of the thing                       |
|    3    | Reads as another substance, or as a drawing                      | Known by its name alone                          |
|    2    | One trace of the value                                           | Placeholder                                      |
|    1    | Value is absent, or its map is constant where the real one varies | Nothing to grade                                |

- Half steps are allowed below 9. From 9 upward only `9`, `9.3`, `9.5` and `10` exist
- Same place counts under one value, the one that owns its cause
- Places without a picture, a position and a size in millimeters do not count and lower nothing
- Judges in doubt between two grades take the lower one and name the place

## [03]-[VALUES]

| [INDEX] | [KEY] | [VALUE]      | [QUESTION_IT_ANSWERS]                                                        |
| :-----: | :---: | :----------- | :--------------------------------------------------------------------------- |
|  [01]   |   C   | Color        | Hues, values and their neighbors are those of the real thing                 |
|  [02]   |   R   | Relief       | Shape is right in height and form, from the unit down to the grain           |
|  [03]   |   S   | Shine        | Light leaves the skin as it does from the real thing                         |
|  [04]   |   L   | Light within | Light enters, scatters, tints and leaves, or is rightly stopped              |
|  [05]   |   F   | Formation    | Parts sit where a cause put them, and all channels tell one event            |
|  [06]   |   V   | Variety      | No two parts are alike, none is out of place, nothing repeats                |
|  [07]   |   D   | Detail       | New true structure appears at each closer view                               |
|  [08]   |   M   | Motion       | Look holds from far to near, and while light, camera or thing moves          |
|  [09]   |   H   | History      | Making, handling, weather and time left their traces                         |
|  [10]   |   B   | Beauty       | People want it                                                               |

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

| [INDEX] | [VIEW]    | [ACROSS]     | [CAMERA]                             | [LIGHT]                 | [GRADES_FIRST]          |
| :-----: | :-------- | :----------- | :----------------------------------- | :---------------------- | :---------------------- |
|  [01]   | `wall`    | 4 m          | Front, from 4 m                      | Overcast, sun           | V, B                    |
|  [02]   | `arm`     | 1 m          | Front, from 1 m                      | Overcast, sun           | C, F, H                 |
|  [03]   | `hand`    | 10 cm        | Front                                | Overcast, raking        | R, D, F                 |
|  [04]   | `lens`    | 1 cm         | Front                                | Overcast, raking        | D, F                    |
|  [05]   | `pore`    | 1 mm         | Front                                | Overcast, raking        | D                       |
|  [06]   | `grazing` | 1 m          | 15° above the plane, lamp mirrored   | Studio, low sun         | R, S                    |
|  [07]   | `body`    | 10 cm sphere | Three-quarter, with a broken edge    | Studio, sun, transmitted | S, L, B                |
|  [08]   | `sweep`   | 10 cm        | Fixed, 6 s                           | Raking lamp turns 360°  | S, M                    |
|  [09]   | `walk`    | 4 m to 10 cm | Straight in, 6 s at 60 frames        | Sun                     | M                       |
|  [10]   | `kin`     | 1 m each     | Front, four seeds, then control ends | Overcast                | V                       |
|  [11]   | `maps`    | 1 m          | Color, roughness, height with scale  | None                    | C, R, S, F              |

- Things smaller than a view are shown at their largest real size: a curtain, a slab, a door
- `body` takes the form the substance has in life: draped cloth, a turned bowl, a pipe, a tile with its edge
- Scale bar and stated width stand beside each picture, outside the crop

Pictures and crops:
- Stills are 3840 × 3840 pixels. `pore` may be 1920 × 1920, as light resolves nothing finer
- 1:1 means one picture pixel for one pixel of the judge's image. No picture is reduced or enlarged after rendering
- Judges get at least five crops of 960 × 960 per still: four at places drawn by seed, one they choose
- A pair is one image of 1920 × 960, two crops side by side. Images above 2000 pixels a side reach a judge reduced
- Whole stills reduced to 1920 serve the first impression and find large places alone
- Bakes of 1 m at 2048, 4096 and 8192 texels are judged in crops at 1:1 texels, 0.49, 0.24 and 0.12 mm each
- At a distance `d` an eye resolves `0.00029 · d`: 1.2 mm from 4 m, 0.29 mm from 1 m, 0.07 mm from 25 cm

Lights:

| [INDEX] | [LIGHT]     | [SETUP]                                                                          |
| :-----: | :---------- | :------------------------------------------------------------------------------- |
|  [01]   | Overcast    | Even gray sky, 6500 K, 10,000 lx. No lamp                                        |
|  [02]   | Sun         | Disc of 0.53°, 45° high, 100,000 lx, with its clear sky                          |
|  [03]   | Studio      | Two soft boxes 40° wide and one black flag, 5000 K, dark room                    |
|  [04]   | Raking      | One lamp 2° wide, 10° above the plane, no fill                                   |
|  [05]   | Transmitted | Even panel behind the body, dark room in front                                   |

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

## [06]-[JUDGING]

### [06.1]-[JUDGES]

- Two judges per round. Neither made the thing, advised its maker or graded an earlier round of it
- Two judges come from two model families where possible, as one family shares its errors
- Judges see pictures, subject name, widths and this file. Maker, round, earlier grades, numbers and code stay hidden
- Prints, patterns, interface and abstract effects take three judges, as people agree less on them than on natural things

### [06.2]-[ROUND]

1. Program checks the kit for void causes, cuts the crops and builds the pairs with neutral file names
2. Each judge sees 8 pairs of ours with the best photograph, then the same pairs with sides exchanged in new order
3. For each pair the judge writes which one is real, which one is wanted, and when it was seen: at once, after a look, not at all
4. Two pairs among them hold two photographs. One pair holds a known bad picture
5. Judge learns which side is ours, then searches every view and crop for places
6. Judge grades the ten values from the places, by section 02 and the tables of section 03
7. Judge compares ours with the opponent in 8 pairs and writes which one is wanted
8. Numbers are opened last. A number that contradicts a grade sends the judge back to the picture, never to the grade

### [06.3]-[DECISION]

- Judges who follow the side and not the picture in 3 or more of 8 exchanged pairs are replaced
- Judges who name a place in a photograph pair, or miss the bad picture, are replaced
- Both judges within 0.5 below 9, or equal from 9 upward -> the lower grade counts
- Wider apart, or one judge passes the thing and the other does not -> a third judge, and the median counts
- First pairs of both judges make 16. Exchanged pairs test the judge and do not count
- Ours is told from the photograph in 12 or more of 16 -> no pass, whatever the grades. Chance gives 12 once in 26
- Ours is wanted over the opponent in fewer than 12 of 16 -> no pass
- New round, new judges. A pass needs both judges of one round, never the best of two rounds

### [06.4]-[RETURN]

Judge writes one row per value, then the decision:

```text
value: Relief   grade: 6
place: hand/raking, crop 3, x 412 y 655, 18 mm wide, large, also in grazing
ours: joint is a dark line without depth
photograph: joint lies 4 mm back, sand floor, torn lip on the upper brick
cause: joint exists in color and is missing in height
```

- One row names the lowest place. Further places follow, worst first, at most five per value
- `photograph` says what the real thing does there, with a size, share or angle a maker can aim for
- Rows praise nothing and propose no code, preset or parameter

Maker gets back:
- Ten grades, the overall grade and every place with its marked crop
- Three places to fix first: those of the lowest value, then those that lower the most values
- What must stay: up to three things no judge could fault
- Names, order and side answers of the judges stay with the lead

### [06.5]-[BRIEF]

Text a judge is given, with the kit:

```text
You judge pictures of <subject>. One of each pair is a photograph, one is made. You did not make either.
Read grading.md, sections 02 to 04 and 09. Open every image at full size. Write the pair answers before you search.
Your work is to find what is wrong. A place counts only with its picture, position and size.
Return the ten rows and the pair answers. Open no other file and ask nobody for earlier grades.
```

### [06.6]-[CONTROL]

Control is a gate before grading, as no single picture shows it:
- Every control has a name of the trade, a unit and limits
- Low, middle and high of each control give a believable thing, seen in `kin`. One broken end closes the gate
- Another seed changes the place and not the kind

## [07]-[VOID]

Void things get no number. They go back and take no judge's time:

| [INDEX] | [CAUSE]                                                  | [FOUND_BY]                                     |
| :-----: | :------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Values not finite, black sheet, sheet missing            | `plates` faults, then an eye on `maps`         |
|  [02]   | One flat color without relief, or subject not to be seen | `plates` faults, eye                           |
|  [03]   | Width wrong by more than 5 percent                       | Known part: brick 215 or 240 mm, thread, coin  |
|  [04]   | Different light, camera, exposure or tone curve in a pair | Gray card                                     |
|  [05]   | Crop below 960 × 960, or enlarged or reduced             | File size against stated width                 |
|  [06]   | Kit older than the code it grades                        | Commit in `drawn.json`                         |
|  [07]   | Judge saw maker, numbers or earlier grades               | Lead                                           |
|  [08]   | Drawn by anything but the shipped shader and its own record: a copy of its formulas, a sketch in another language, another build | Program that draws writes source, route and digest into the kit |
|  [09]   | Rows of one round drawn by different routes (Metal GPU, the shader's source on a processor) | Route in the kit, one route a round |

Void references are replaced, and ours is graded against the next one:
- False relief: black halos, floating or swollen parts, worms on flat metal
- Unlike subject: red brick beside yellow brick, a pebble face beside crushed stone, tartan beside open weave
- Fewer texels than the crop has pixels, for Detail and Relief at that view
- Shade or highlights baked into color, for Color, Relief and Shine
- Photograph with background in the crop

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
- `tests/support/cpp/plates/plates.py`: values not finite, outside limits, black or flat, relief in micrometers
- `tests/support/cpp/plates/distance.py`: mean color at 0.25, 1 and 4 mm per texel, limit 0.03
- `tests/support/cpp/plates/scene.py`: one scene for ours and a set, whole, grazing, close and three maps, 480 pixels each
- `tests/support/cpp/metal/appearance.cpp`: `color`, `gloss`, `contrast`, `sheen`, `edges`, `direction`, `relief`, `form`, `agreement`, `repetition`, `independence`
- `close/measure.py`: sharpness, tone, hue spread and roughness spread of the sets, in `close/measured.json`

What is missing, in order of need:
1. Stills of 3840 pixels for `arm`, `hand`, `lens`, `pore` and `grazing`, evaluated at their own scale
2. Overcast, sun, raking and transmitted light with a gray card, and a plain sRGB curve
3. Crops at 1:1, blind pairs with exchanged sides, a file of answers
4. `sweep`, `walk`, `kin` and the flicker measure
5. `body` with outline, broken edge and light behind
6. Macro photographs with known width for `lens` and `pore`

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

Views of the other classes:
- Effects: whole run at 3840 × 2160 and 60 frames, stills at birth, peak and end, crops at 1:1, over black, gray, white and a real plate
- Films: 8 s at 3840 × 2160, frames at 1:1, with skin, a gray ramp, a point lamp in the dark and a moving edge
- Prints: sheet at 30 cm from the eye, 10 cm, 1 cm and 1 mm across, flat, tilted and raking
- Patterns: 3 by 3 repeats on `wall`, then as a print
- Interface: every state at 1×, 2× and 3×, light and dark, over busy and plain ground, at full frame rate
- Scenes: camera path of 10 s, five stills, then `hand` on three things the judge picks

Photograph means a filmed effect, a frame from the camera and stock, a print under a loupe, or the best interface that is in use.

## [10]-[CALIBRATION]

Judges grade three rows of these tables before their first round, unseen, and compare. Differences above 1.0 are talked through on the picture.

- Sheets: `grading/<family>-<name>.jpg` beside this file. Ours above, reference below: whole, grazing, close, color, roughness, height
- Photographs below ours fill the first two panels with the whole and its enlarged middle. Other panels stay empty
- Grades are provisional and come from one judge who knew which row is ours
- Panels have 480 pixels. `lens`, `pore`, `sweep`, `walk` and `kin` are missing, so `D` and `M` rest on whole beside close
- Keys: C Color, R Relief, S Shine, L Light within, F Formation, V Variety, D Detail, M Motion, H History, B Beauty

Ours:

| [INDEX] | [SHEET] | [C] | [R] | [S] | [L] | [F] | [V] | [D] | [M] | [H] | [B] | [ALL] | [LOWEST_PLACE] |
| :-: | :- | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :- |
| [01] | `sandfaced` | 5.5 | 5 | 3.5 | 4 | 5 | 5 | 4 | 4.5 | 4.5 | 5 | 4.5 | Faces smooth between slits, no sand, one shine |
| [02] | `reclaimed` | 5.5 | 4 | 3 | 4 | 4 | 4.5 | 4 | 4.5 | 3.5 | 4.5 | 4.0 | Mortar reads as terrazzo, bricks as flat cut-outs with wavy rims |
| [03] | `molded` | 4.5 | 4.5 | 3 | 4 | 4.5 | 4 | 3.5 | 4 | 3 | 4 | 3.9 | Same black ticks on each brick, mortar and face one shine |
| [04] | `extruded` | 4.5 | 4 | 3 | 4 | 4.5 | 3 | 3 | 4 | 2.5 | 3 | 3.5 | Bald plastic faces, two odd dark bricks in one column |
| [05] | `bianco_sardo` | 4 | 3 | 4 | 3 | 3.5 | 3.5 | 3 | 4 | 2.5 | 3.5 | 3.4 | Close: smoke clouds with white outlines, mica as holes |
| [06] | `hessian` | 4 | 4 | 3 | 2.5 | 4 | 4 | 2.5 | 3 | 3 | 3.5 | 3.3 | Close: shredded ribbon ends and gray holes, no round yarn |
| [07] | `rosa_porrino` | 4 | 3 | 4 | 3 | 3.5 | 3 | 3 | 4 | 2.5 | 3.5 | 3.3 | Feldspar in one terracotta, brushed like paint |
| [08] | `baltic_brown` | 4 | 3 | 4 | 2.5 | 3 | 3 | 3 | 4 | 2.5 | 3.5 | 3.2 | Camouflage patches, no ovoid with a rim, too orange |
| [09] | `board_marked` | 4 | 3 | 3 | 3 | 3.5 | 3 | 3.5 | 3 | 3 | 2.5 | 3.1 | One cloud stain runs across all boards, ruled joints |
| [10] | `denim` | 4 | 4.5 | 3 | 3 | 4.5 | 3.5 | 3.5 | 3 | 2 | 3.5 | 3.0 | Yarn reads as bullets, square white weft, gray from afar |
| [11] | `tartan` | 5 | 3.5 | 2.5 | 2.5 | 4.5 | 4 | 2 | 3 | 2 | 4 | 3.0 | Whole holds, close is torn paper strips and wire hairs |
| [12] | `cable` | 3 | 5 | 3 | 2.5 | 4.5 | 4 | 2.5 | 3 | 2 | 3.5 | 3.0 | Close: strands dissolve into spatter over a gray floor |
| [13] | `spangle_regular` | 3.5 | 3 | 4 | 3 | 3.5 | 3.5 | 3 | 3 | 2 | 3.5 | 3.0 | Reads as stone chips, hatch lines end at each border |
| [14] | `kashmir_white` | 3.5 | 3 | 3 | 3 | 2.5 | 2.5 | 3 | 3.5 | 2.5 | 3 | 2.9 | Garnets as round stickers, no gray streaks |
| [15] | `blue_pearl` | 3 | 3 | 4 | 2 | 3 | 3 | 2.5 | 3 | 2.5 | 3 | 2.9 | Flash is painted blue and does not turn with light |
| [16] | `trowelled` | 2.5 | 2 | 3 | 3 | 3 | 2.5 | 3 | 2.5 | 3 | 2 | 2.6 | Arcs read as tire tracks, height is even noise |
| [17] | `herringbone` | 3 | 3.5 | 2.5 | 2 | 3 | 3 | 1.5 | 2.5 | 2 | 2 | 2.5 | Close: flakes with holes in place of yarn |
| [18] | `carpet_cut` | 2 | 2.5 | 2.5 | 1.5 | 3 | 3 | 2 | 2 | 2 | 1.5 | 2.2 | 49% of close view is black, sticks in place of tufts |
| [19] | `green_copper` | 3 | 2 | 2 | 2 | 2 | 2.5 | 2 | 3 | 2 | 2 | 2.2 | Cloud mask in two greens, no runs, seams or brown |
| [20] | `washed` | 5 | 4.5 | 1 | 3.5 | 4.5 | 4.5 | 4 | 4 | 3 | 4.5 | 2.0 | Roughness map is 0.03 everywhere, a mirror for concrete |
| [21] | `bronze_streaks` | 3 | 2.5 | 1 | 2 | 2.5 | 2.5 | 2 | 3 | 3 | 2 | 2.0 | Two flat inks, one roughness for metal and patina |
| [22] | `brown_copper` | 3 | 1.5 | 3.5 | 1.5 | 1.5 | 1.5 | 2 | 2.5 | 1 | 2.5 | 2.0 | Clean brushed copper, no patina to grade |
| [23] | `velvet` | 3 | 2 | 1.5 | 1.5 | 1.5 | 3 | 1.5 | 1.5 | 1.5 | 1.5 | 1.8 | Wet plastic beads, no pile and no soft edge glow |
| [24] | `black_sulfide` | 2 | 1.5 | 3 | 1.5 | 1.5 | 1.5 | 2 | 2.5 | 1 | 2 | 1.8 | One dark tint under straight lines, no worn edge |
| [25] | `carpet_loop` | 2.5 | 1.5 | 2 | 1.5 | 1 | 2 | 1.5 | 1 | 1 | 1 | 1.5 | Whole shows posts on a board, close shows sea urchins |
| [26] | `flash_rust` | — | — | — | — | — | — | — | — | — | — | Void | Maps are black, sheet is missing at grazing |
| [27] | `layered_rust` | — | — | — | — | — | — | — | — | — | — | Void | Maps are black, sheet is missing at grazing |
| [28] | `pitted_rust` | — | — | — | — | — | — | — | — | — | — | Void | Maps are black, sheet is missing at grazing |
| [29] | `weathering_steel` | — | — | — | — | — | — | — | — | — | — | Void | One flat gray, no relief and no rust |

What keeps each family down:
- Brick 3.5 to 4.5: masses and layout are right, one gloss, bald faces, the same tick marks, nothing new under 1 cm
- Granite 2.9 to 3.4: right minerals and shares, cut out and laid side by side, brushed inside, no pits or saw traces
- Concrete 2.0 to 3.1: clouds and arcs laid over a clean plane, no sand, no pores of mixed size
- Cloth 1.5 to 3.3: whole views can hold, close views break into holes, ribbons, sticks and beads
- Copper 1.8 to 2.2: two inks and a mask, or no patina at all
- Iron: void

Reference sets, as downloaded:

| [INDEX] | [SET] | [C] | [R] | [S] | [L] | [F] | [V] | [D] | [M] | [H] | [B] | [ALL] | [LOWEST_PLACE] |
| :-: | :- | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :- |
| [01] | `fabric/polyhaven-hessian-380` | 7.5 | 7 | 5.5 | 5 | 8 | 7 | 6 | 7 | 6.5 | 7 | 6.0 | Blurred fibers at 1 cm |
| [02] | `brick/polyhaven-castle-brick-02-red` | 8.5 | 7.5 | 5 | 6 | 8.5 | 8 | 4.5 | 7 | 8.5 | 8 | 5.5 | Smeared fill in shadows, roughness is color turned over |
| [03] | `rusty_metal_02` | 8 | 7 | 4.5 | 5 | 8 | 7.5 | 5 | 7 | 8 | 7.5 | 5.5 | Soft grains close up, white ground without metal shine |
| [04] | `fabric/polyhaven-denim-fabric-06` | 7 | 6.5 | 4 | 5 | 7.5 | 7 | 6 | 6.5 | 6.5 | 6.5 | 5.0 | Roughness is color turned over, r = -0.99 |
| [05] | `carpet/polyhaven-dirty-carpet` | 7.5 | 6.5 | 4 | 5.5 | 8 | 8 | 5 | 6.5 | 7.5 | 7 | 5.0 | Height is a blur without strands |
| [06] | `brick/reclaimed-lime-mortar` | 8 | 6.5 | 4 | 5.5 | 7.5 | 7.5 | 4 | 7 | 7.5 | 7 | 5.0 | Bricks swell like pillows, one gloss |
| [07] | `brick/sandfaced-yellow` | 7 | 5.5 | 4 | 5.5 | 7 | 5.5 | 4 | 6.5 | 6 | 6 | 5.0 | Black halo along each joint |
| [08] | `brick/plain-red` | 6 | 5.5 | 4 | 5 | 6 | 5 | 4 | 6.5 | 4.5 | 5 | 5.0 | Same black halo, one brick tone |
| [09] | `brick/smooth-red` | 6 | 5.5 | 3.5 | 5 | 6 | 5 | 4 | 6.5 | 4.5 | 5 | 4.5 | Embossed skin, flat gloss |
| [10] | `concrete/exposed-aggregate` | 7.5 | 3 | 4 | 5.5 | 7.5 | 7 | 4 | 6 | 5.5 | 6 | 4.0 | False relief, stones float in black moats |
| [11] | `copper/patina-panels` | 6.5 | 2.5 | 4 | 4 | 6.5 | 6 | 4 | 5.5 | 5.5 | 4.5 | 3.5 | False relief, patina turns to worms |

- Crops at 1:1 texels, 480 pixels each: `grading/references-1to1.jpg`. Relief and Shine come from the lit sheets where there is one
- `polyhaven-castle-brick-02-red` has no lit sheet. Its Relief and Shine come from its maps
- Sets lead ours by 2 to 5 points in Color, Formation, Variety and History, because a camera saw the real thing
- Sets fall in Shine, Relief and Detail, because no camera measured them
- `crystals/photos/porrino.jpg` and `rapbrown.jpg` show 10 for Formation and Variety: contacts, chains of mica, rims, cracks

Reading of the scale:
- 1.5 to 4.5: where ours stand
- 3.5 to 6: where downloaded sets stand
- 8: where a judge first has to look twice
- 9.5: where judges can no longer tell ours from the best photograph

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
