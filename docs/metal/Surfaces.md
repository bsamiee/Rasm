# [SURFACES]

## [01]-[PROPERTIES]

Fields of the [surface record](../../libs/cpp/graphics/materials/texel.h) are the properties it exchanges with [OpenPBR](https://academysoftwarefoundation.github.io/OpenPBR/). They also hold formation history, separate conductor colors and directional slope statistics. Use each field's own units and range. Coat and film weights describe coverage, while specular weight scales a reflection.

| [INDEX] | [PROPERTY]                         | [UNIT_AND_RANGE]            | [MEANING]                                                          |
| :-----: | :--------------------------------- | :-------------------------- | :----------------------------------------------------------------- |
|  [01]   | Base color and weight              | Linear RGB, `0–1`           | Diffuse albedo without shading, highlights or occlusion            |
|  [02]   | Diffuse roughness                  | `0–1`                       | Flatter falloff of dusty, porous bodies (plaster, clay, brick)     |
|  [03]   | Metalness                          | 0 or 1 per constituent      | Conductor or dielectric. A fraction is the share metal covers      |
|  [04]   | Metal color and edge tint          | Linear RGB, `0–1.1`         | Reflectance head-on, and a multiplier on Schlick at 82°            |
|  [05]   | Specular weight and color          | `0–1`, RGB                  | Strength and tint of a dielectric's reflection, never its width    |
|  [06]   | Specular IOR                       | `1–5`                       | Index `n` in air reflects `((n − 1) / (n + 1))²` head-on           |
|  [07]   | Roughness                          | `0–1`, GGX `α = r²`         | Intrinsic spread, without relief counted as slope variance         |
|  [08]   | Haze color, share and roughness    | RGB, `0–1`, `0–1`           | Share of each band a second, wider lobe takes (polish, lacquer)    |
|  [09]   | Anisotropy                         | Slope moment, 2 components  | `e (cos 2φ, sin 2φ)` along brushing, turning, fibers and grain     |
|  [10]   | Retroreflection                    | `0–1`                       | Share returned to its source (road beads, reflective sheeting)     |
|  [11]   | Transmission weight, color, depth  | `0–1`, RGB, meters          | Clear body reaching its color at the depth, so thickness tints     |
|  [12]   | Transmission scatter, dispersion   | RGB, `−1–1`, inverse Abbe   | Cloudiness, its direction, and wavelength dependence of the index  |
|  [13]   | Subsurface weight, color, radius   | `0–1`, RGB, meters per band | Light leaving beside its entry, at a mean free path per band       |
|  [14]   | Coat weight, color, roughness, IOR | `0–1`, RGB, `0–1`, `1–5`    | Varnish, glaze or water. Color is the tint after in and out        |
|  [15]   | Coat darkening                     | `0–1`                       | Darkening by light trapped under the coat, over the dry base color |
|  [16]   | Coat height and thickness          | Meters                      | Leveled relief with its own normal, deep in pools, thin on edges   |
|  [17]   | Fuzz weight, color, roughness      | `0–1`, RGB                  | Grazing fibers and dust. Low is upright velvet, high settled dust  |
|  [18]   | Thin film weight, thickness, IOR   | `0–1`, µm, `1–5`            | Interference of oxides, oil, pearl, anodizing and heat tint        |
|  [19]   | Emission luminance and color       | Candela per m², RGB         | Embers, screens, neon. Heat takes its blackbody color              |
|  [20]   | Opacity, thin wall                 | `0–1`, switch               | Holes and mesh, then sheets with no inside (leaves, paper, panes)  |
|  [21]   | Height and slope                   | Meters, meters per meter    | One signal: height for silhouette and wear, slope for light        |
|  [22]   | Slope variance and direction       | Squared slope               | Trace and pair `(Cxx − Cyy, 2Cxy)` of unresolved covariance C      |
|  [23]   | Element and constituent            | Integer                     | Which brick, board or crystal, and which substance in it           |
|  [24]   | Glint density and roughness        | Facets per m², `0–1`        | How many facets flash alone, and how wide each one scatters        |

## [02]-[MEASURED_OPTICS]

Keep the source with each optical value. The [optical records](../../libs/cpp/graphics/shading/surfaces/substances.h) distinguish measurements, fits and assumptions even within one pigment. Colors of whole substances give linear Rec.709 means and deviations with the count of samples, as a lone sample gives no estimate of population spread.

| [INDEX] | [QUANTITY]                | [EXAMPLES]                                                                                         |
| :-----: | :------------------------ | :------------------------------------------------------------------------------------------------- |
|  [01]   | Metal color               | Aluminium `0.91 0.92 0.92`, iron `0.53 0.51 0.49`, copper `1.05 0.69 0.56`, gold `1.05 0.78 0.34`  |
|  [02]   | Diffuse albedo, ECOSTRESS | White marble `0.83 0.81 0.74`, concrete `0.34 0.30 0.25`, red brick `0.21 0.07 0.04`               |
|  [03]   | IOR and Abbe number       | Water 1.333 and 56, window glass 1.52 and 64, sapphire 1.77 and 72, diamond 2.42 and 55            |
|  [04]   | Transport path, mm        | Reduced from Jensen: marble `0.46 0.38 0.33`, whole milk `0.39 0.31 0.26`, skin 1 `1.30 0.95 0.67` |
|  [05]   | Core roughness, MERL fits | Aluminum 0.114, blue acrylic 0.081, cherry 235 0.398, green latex 0.658, blue fabric 0.778         |
|  [06]   | Film thickness, µm        | Authored: blue anodized titanium 0.046, mother of pearl and soap film 0.42                         |

- Preserve values above 1 in linear Rec.709 or convert to a wider gamut. Clamping red changes both gold and copper
- Store dispersion as `1 / Vd` for Abbe number `Vd = (nd − 1) / (nF − nC)`. Use indices at the same spectral lines throughout
- Use `1 / (σa + σs′)` for the transport mean free path. The ordinary mean free path uses scattering `σs` before reduction by `1 − g`
- Take index and extinction per band for a metal under a thin film, as reflectance alone loses the phase that colors the film
- Keep the core and haze together in a two-lobe fit. The blue acrylic fit assigns 0.625 of the reflection to the broader lobe
- Mix pigments by absorption and scattering, so hue shifts with density as it does in fired clay, dye and paint
- Mix two colorants over the eight bands of `Band_spectrum`, which end at 380, 440, 470, 500, 530, 560, 590, 620 and 781 nm and weigh the CIE 1931 observer under D65. One color made darker or paler can stay in RGB
- Give a pigment the index, size and packing of its grains. Grains near the index of their binder hide little (chalk in oil), coarse ones shade themselves, and crowded ones turn back less light
- State oxides dissolved in a glass as absorption per meter for each ion, as they scatter nothing

## [03]-[FORMATION]

Surfaces record what formed them. Each stage takes the surface formed so far and returns the next, so features line up the way they do in the world:
1. Body: constituents, their sizes and orientation (crystals, fibers, aggregate, bedding, grain), in a three-dimensional metric block
2. Making: what shaped it (cast, fired, extruded, sawn, split, turned, rolled, woven, hammered, polished), leaving tool relief in one direction
3. Assembly: units, joints, bond, tolerance and tilt, with each unit cut from another place in the block
4. Damage: chips at arrises, cracks that branch and end on each other, spalls that show the body beneath
5. Chemistry: oxide, patina, efflorescence, carbonation and stain, growing from exposed or wet places outward
6. Deposition: dust on upward faces, dirt in cavities, runoff down the wall from a source, growth in shade
7. Wear: polish and loss on high places and edges, exposing earlier layers in reverse order
8. Moisture: darkened pores, a leveling film, puddles filled to one level

Fresh brick, painted brick and burnt brick share a body and differ in their stages. Callers add, reorder or remove one.

- Hold the place on the wall apart from the place in raw stock, which assembly turns and shifts per unit, so no vein or ring crosses a joint
- Evaluate assembly before the body it cuts, though it formed later, as the body reads its stock
- Carry height and its derivative through smooth stages. At a chip boundary keep the separate faces and their pixel coverage
- For a leveling coat, sample the ground over the leveling radius. Its height and slope can differ from those at the pixel footprint
- Cut loss into height first, then read color, roughness and constituent from the layer it exposes
- Leave later stages what they need (pores, moisture, oxide, deposit, wear, distance to the unit's edge)
- Resample a pure field at nearby positions for a local stencil. Store an intermediate when a stage needs other groups' finished relief
- Derive sky exposure and its bent normal, curvature at a stated radius, runoff, erosion and standing water from that relief

## [04]-[MIXING]

Disjoint patches answer with their area-weighted radiance under the same light, which a single record approximates. Normalize a lobe's parameters over the patches contributing to it and keep its total weight separately. An absent lobe contributes zero.

| [INDEX] | [PROPERTY]                   | [AVERAGE]                                                                                   |
| :-----: | :--------------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Every share                  | Area times opacity, so the unused color of a hole never bleeds into its edge                |
|  [02]   | Color of a lobe              | Color times weight by the area that has the lobe. Metal and dielectric colors average apart |
|  [03]   | Roughness                    | `r⁴`, by reflected light. Lobes too far apart for one stay a core and a haze                |
|  [04]   | Anisotropy                   | Slope moment by its share of `r⁴`, so crossed directions cancel to round                    |
|  [05]   | Dielectric IOR               | Match normal-incidence reflectance. Refraction at other angles can still differ             |
|  [06]   | Transmission color           | Add optical depth along one path. Average transmittance across separate paths               |
|  [07]   | Coat, film and fuzz values   | By the area each layer covers, so 100 µm of lacquer over half a pixel stays 100 µm          |
|  [08]   | Films of different thickness | No average exists, as interference is not linear. Light each film and mix the results       |
|  [09]   | Element and constituent      | Select by visible area with a stable tie break when only one identifier fits                |
|  [10]   | Glints                       | Average density by area. Average facet width `r²` by the number of contributing facets      |

- Light metal and dielectric apart where a renderer takes one base color, and mix the lit results by metalness
- For positive reference depth and transmittance, extinction per meter is `−ln(color) / depth`. Handle zero depth by its material convention
- In a [blend](../../libs/cpp/graphics/materials/composition.h), a minority of flakes can supply every glint and retain their width

## [05]-[SCALES]

Choose scales from the processes visible in the reference. These dimensions illustrate a masonry wall.

| [INDEX] | [SCALE]               | [STRUCTURE]                                                                             |
| :-----: | :-------------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | Wall, over 1 m        | Batch, kiln, quarry bed, runoff and weather exposure, which break tiling                |
|  [02]   | Unit, 1 cm to 1 m     | Bricks, boards, veins, folds, knots, chips, stains and hammer marks                     |
|  [03]   | Grain, 0.5 mm to 1 cm | Aggregate, crystals, fibers, weave, tool marks and cracks                               |
|  [04]   | Pore, under 0.5 mm    | Pores, sand, scratches and dust, seen as shape up close and as a slope spread from afar |

Transform height derivatives and slope covariance into one metric tangent frame using both surface steps, including their skew. Keep the resolved slope in the normal. A tilted plane has a constant slope and zero slope variance.

For normalized footprint weights, the mean slope is `m = Σ wᵢ mᵢ`. The unresolved variance is `v = Σ wᵢ (vᵢ + ‖mᵢ − m‖²)`. Combining fields at the same position instead requires their cross-covariance. Subtracting a field from itself cancels its variance too.

Roughness that includes hidden relief ([resolved roughness](../../libs/cpp/graphics/materials/texel.h)) is `r_eff = saturate(r⁴ + v)^(1/4)` separately for body and coat. This approximation adds only the slope spread lost to filtering. A local derivative alone cannot determine it.

## [06]-[FIDELITY]

| [INDEX] | [READS_AS_SYNTHETIC]            | [POSSIBLE_CAUSE]                 | [REBUILD]                                                        |
| :-----: | :------------------------------ | :------------------------------- | :--------------------------------------------------------------- |
|  [01]   | Camouflage blotches of 2 colors | One thresholded noise as a mask  | Growth from sources with nucleation, fronts and halos            |
|  [02]   | Soft, wormy veins of even width | Warped sine or ridged noise      | Fracture sheets that branch, taper, offset and cross by age      |
|  [03]   | Uniform plastic sheen           | Constant roughness, one lobe     | Roughness from polish, grain, pores and handling, with haze      |
|  [04]   | Painted-on damage               | Color changed without height     | Loss cut into height, its broken face showing the body           |
|  [05]   | Identical chips, holes and dots | One size and shape per cell      | Power-law sizes, facets, clusters, rare extremes, overlaps       |
|  [06]   | Independent maps                | Separate noise per channel       | One event in every channel: rust is lower, rougher and darker    |
|  [07]   | Visible tiling                  | One frequency and a fixed period | Metric domain, or stochastic tiling that keeps the histogram     |
|  [08]   | Straight, computer-drawn edges  | Analytic outline alone           | Tolerance per unit, wander, arris wear, crumbling at the grain   |
|  [09]   | Soft, melted detail             | Blurred masks and low octaves    | Crisp veins and arrises, softened by the pixel's footprint alone |
|  [10]   | Embossed or exaggerated look    | Height and contrast guessed      | Relief in meters, tone within the spread of measured samples     |

## [07]-[CONTROLS]

- State sizes in meters, angles in radians, abundance as area or volume fraction, and age as time or dose
- Give each stage one record. Expose spread beside the mean when the caller controls a population's variation
- Offer uniform and spatial values for local controls. Bind shared choices at the scale they govern
- Derive counts, search radii, filter widths and bounds from authored values
- Define presets beside their record in JSON. Use `base` for inherited values and reference measured constants unchanged
- Name a material for its substance and a preset for its variety, such as Calacatta or Nero Marquina for `marble`
- Keep defaults where a caller constructs the record, never inside the evaluation

## [08]-[ORNAMENT]

The [field designs](../../libs/cpp/graphics/materials/fields/chains.json) keep each fill separate from the drawing.

- In `star_compartments`, set the ornament reading to `address`. Lane x gives a stable 24-bit draw for the cell, y its index in the repeat, z its kind and w the filtered area of the straps. Feed x to `element` for variation, y to a picture layer or z to a row of color knots. Use any of these fields for the share of a material layer. Apply w last to keep a strap continuous across the fills
- For a fitted [scroll](../../libs/cpp/graphics/vector/scrolls.h), give `field_stroke.waypoints` a `region` of SVG path data, a `scroll` record, an optional `leaf` outline and the meters per drawing `unit`. With `crossing` set to 1 the stem runs through the widest opening at `bearing` radians, stopping at the outline in each direction. `clearance` sets the space for curls and leaves. A guide supplied to `vector_paths_scroll` takes precedence
- In `nested_paisley`, each oval has half width `a`, half height `b`, taper `second.x` and bend `second.y`. Keep `a × bend / b³` fixed to share the curved spine across rows. Bind each covered area to its own ink, picture or substance. In `paired_leaves`, the second lattice step shifts the next row by half the first step
- Set [cartouches](../../libs/python/blender/imaging/rasters/lettering.py) on an RGBA picture or a set of ink plates. Give the font file or Fontconfig pattern, text in reading order and its language. HarfBuzz shapes each line before fitting the outlines. The frames follow the four edges clockwise. Measure margin, frame height, length and gap against the shorter side of the page

## [09]-[LIFTED_SURFACES]

Build the support first, including the walls and contents of a recess. A positive `clearance` on [material_layer](../../libs/cpp/graphics/materials/composition.h) holds its `with` material above the support. `share` cuts openings, `thickness` sets the section and `backing` tints the reverse and cut edges. At zero leveling the sheet follows the support. At full leveling its underside stands at the stated clearance above the reference plane. The [cast drain](../../libs/cpp/graphics/materials/metals/chains.json) uses this to bridge a channel.

One additional sheet can hang above the continuous relief at a texel. The bake keeps `coat_height` on the support. It stores `sheet_height`, `reverse_height` and `sheet_coverage` separately, with color, roughness and metalness for each side. A [rolled coat](../../libs/cpp/graphics/materials/coatings/paint.h) presents the back of the lowest coat that came away. Use `loose_scale`, `hanging_paper` or `lifted_leaf` with a field for clearance to lift a broken edge.

The viewport traces both faces and the edge at half coverage. In Blender, [sheet_mesh](../../libs/python/blender/authoring/materials/surfaces/outputs.py) takes the original grid, normals, quads and UV chart. Place the returned mesh beside the displaced support. Each quad with mean coverage of at least half contributes two faces. Exposed edges join them, so the grid must resolve the smallest opening.

## [10]-[STOCK_AND_AGE]

- For [round stalks](../../libs/cpp/graphics/materials/wood/sawing.h) give the saw and culm the same radius and wall. `sheared` cuts at the foot for positive bevel and at the head for negative bevel. The stem width in the layout scales the cut and the bore together
- [Pear veneer](../../libs/cpp/graphics/materials/wood/chains.json) takes its pore and ray populations from the `pear` wood record. Change the saw cut, tooling and stain independently of the anatomy
- [Linoleum](../../libs/cpp/graphics/materials/polymers/chains.json) binds wood and cork in an oxidized drying oil and resin matrix pressed onto jute. In `drying_oil`, `yellowing` follows accumulated exposure. `amber` sets the reversible absorption limit, `darkening` its time in years and `clearing` the daylight years that remove the same fraction. Use `hidden` to trace furniture and rugs across the wear and light fields
