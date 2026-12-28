# [SURFACES]

## [01]-[PROPERTIES]

The [surface record](../../libs/cpp/graphics/materials/texel.h) names the properties it exchanges with [OpenPBR](https://academysoftwarefoundation.github.io/OpenPBR/). It also carries formation history, separate conductor colors and directional slope statistics. Use each field's own units and range. Coat and film weights describe coverage, while specular weight scales a reflection.

| [INDEX] | [PROPERTY]                         | [UNIT_AND_RANGE]            | [MEANING_AND_DRIVER]                                                                                     |
| :-----: | :--------------------------------- | :-------------------------- | :------------------------------------------------------------------------------------------------------- |
|  [01]   | Base color and weight              | Linear RGB and weight `0–1` | Diffuse albedo of a dielectric, free of shading and highlights. Occlusion stays out of both              |
|  [02]   | Diffuse roughness                  | `0–1`                       | Flattens the diffuse falloff of dusty and porous bodies (plaster, clay, concrete, brick)                 |
|  [03]   | Metalness                          | 0 or 1 per constituent      | Conductor against dielectric. A fraction is the share of a pixel that metal covers                       |
|  [04]   | Metal color and edge tint          | Linear RGB, `0–1.1`         | Reflectance at normal incidence and a multiplier on Schlick reflectance at 82°                           |
|  [05]   | Specular weight and color          | `0–1`, RGB                  | Strength and tint of a dielectric's reflection. Roughness controls the width of the highlight             |
|  [06]   | Specular IOR                       | `1–5`                       | A dielectric of index n in air reflects `((n − 1) / (n + 1))²` head-on                                  |
|  [07]   | Roughness                          | `0–1`, GGX `α = r²`         | Intrinsic spread of the highlight. Keep relief already in this lobe out of the unresolved slope variance |
|  [08]   | Haze color, share and roughness    | RGB, `0–1`, `0–1`           | Share of each band a second, wider lobe takes from the core, as polished metal, lacquer and gloss show   |
|  [09]   | Anisotropy                         | Slope moment, 2 components  | `e (cos 2φ, sin 2φ)`, unequal slope spread along brushing, turning, fibers and wood grain                |
|  [10]   | Retroreflection                    | `0–1`                       | Share of the reflection returned to its source (glass beads in road paint, reflective sheeting)          |
|  [11]   | Transmission weight, color, depth  | `0–1`, RGB, meters          | Light through a clear body. Color is reached at the depth, so thickness tints glass, ice and gems        |
|  [12]   | Transmission scatter, dispersion   | RGB, `−1–1`, inverse Abbe   | Cloudiness, scattering direction and wavelength dependence of the index. Zero dispersion is achromatic   |
|  [13]   | Subsurface weight, color, radius   | `0–1`, RGB, meters per band | Light leaving beside where it entered. Radius records a mean free path for each band                      |
|  [14]   | Coat weight, color, roughness, IOR | `0–1`, RGB, `0–1`, `1–5`    | Varnish, lacquer, glaze, water. Color is the tint after passing in and out                               |
|  [15]   | Coat darkening                     | `0–1`                       | Darkening by light trapped under the coat. Base color stays that of the dry body                         |
|  [16]   | Coat height and thickness          | Meters                      | A coat levels the relief under it, pools in low places and thins on edges, so it has a normal of its own |
|  [17]   | Fuzz weight, color, roughness      | `0–1`, RGB                  | Fibers and dust at grazing angles. Low roughness is upright fiber (velvet, moss), high is settled dust   |
|  [18]   | Thin film weight, thickness, IOR   | `0–1`, µm, `1–5`            | Interference of oxides, oil, soap, pearl, anodizing and heat tint                                        |
|  [19]   | Emission luminance and color       | cd/m², RGB                  | Lava, embers, screens, neon, phosphors. Blackbody temperature gives heat its color                       |
|  [20]   | Opacity, thin wall                 | `0–1`, switch               | Holes, frayed edges and mesh, then sheets with no interior (leaves, paper, single panes)                 |
|  [21]   | Height and slope                   | Meters, meters per meter    | One signal. Height moves the silhouette and decides dirt and wear, slope lights relief no mesh resolves  |
|  [22]   | Slope variance and direction        | Squared slope               | The trace of the unresolved slope covariance C and the pair `(Cxx − Cyy, 2Cxy)` for each surface         |
|  [23]   | Element and constituent            | Integer                     | Which brick, board or crystal, and which substance (matrix, vein, chip, mortar), to recolor or age one   |
|  [24]   | Glint density and roughness         | Facets per m², `0–1`        | How many facets can flash individually and how wide a highlight each face scatters                        |

## [02]-[MEASURED_OPTICS]

Keep the source with each optical value. The [optical records](../../libs/cpp/graphics/shading/surfaces/substances.h) distinguish measurements, fits and assumptions even within one pigment. Colors of whole substances give linear Rec.709 means and deviations with the count of samples, as a lone sample gives no estimate of population spread.

| [INDEX] | [QUANTITY]            | [EXAMPLES]                                                                                                                         |
| :-----: | :-------------------- | :--------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Metal color           | Aluminium `0.91 0.92 0.92`, iron `0.53 0.51 0.49`, copper `1.05 0.69 0.56`, gold `1.05 0.78 0.34`                                  |
|  [02]   | Diffuse albedo        | ECOSTRESS white marble `0.83 0.81 0.74`, construction concrete `0.34 0.30 0.25`, bare red brick `0.21 0.07 0.04`, asphalt `0.08 0.07 0.06` |
|  [03]   | IOR and Abbe number   | Water 1.333 and 56, acrylic 1.49 and 58, window glass 1.52 and 64, sapphire 1.77 and 72, diamond 2.42 and 55                       |
|  [04]   | Transport path, mm    | From Jensen's reduced coefficients, marble `0.46 0.38 0.33`, whole milk `0.39 0.31 0.26`, skin 1 `1.30 0.95 0.67`                       |
|  [05]   | Core roughness        | MERL backscatter fits for aluminum 0.114, blue acrylic 0.081, cherry 235 0.398, green latex 0.658, blue fabric 0.778                  |
|  [06]   | Film thickness, µm    | Authored examples include blue anodized titanium 0.046, mother of pearl 0.42 and soap film 0.42                                      |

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

The reference for disjoint patches is their area-weighted radiance under the same light. A single record approximates that mixture. Normalize a lobe's parameters over the patches contributing to it and keep its total weight separately. An absent lobe contributes zero.

| [INDEX] | [PROPERTY]                   | [AVERAGE]                                                                                   |
| :-----: | :--------------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Every share                  | Area times opacity, so the unused color of a hole never bleeds into its edge                |
|  [02]   | Color of a lobe              | Color times weight by the area that has the lobe. Metal and dielectric colors average apart |
|  [03]   | Roughness                    | `r⁴`, by reflected light. Lobes too far apart for one stay a core and a haze                |
|  [04]   | Anisotropy                   | Slope moment by its share of `r⁴`, so crossed directions cancel to round                    |
|  [05]   | Dielectric IOR               | Match normal-incidence reflectance. Refraction at other angles can still differ              |
|  [06]   | Transmission color           | Add optical depth along one path. Average transmittance across separate paths                |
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

The [resolved roughness channel](../../libs/cpp/graphics/materials/program.h) uses `r_eff = saturate(r⁴ + v)^(1/4)` separately for body and coat. This approximation adds only the slope spread lost to filtering. A local derivative alone cannot determine it.

## [06]-[FIDELITY]

| [INDEX] | [READS_AS_SYNTHETIC]            | [POSSIBLE_CAUSE]                 | [REBUILD]                                                                                                   |
| :-----: | :------------------------------ | :------------------------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Camouflage blotches of 2 colors | One thresholded noise as a mask  | Growth from sources through a reaction or transport field, with nucleation, fronts and halos                |
|  [02]   | Soft, wormy veins of even width | Warped sine or ridged noise      | Fracture sheets through a folded volume, with branching, tapering, offset, wall alteration and crossing age |
|  [03]   | Uniform plastic sheen           | Constant roughness, one lobe     | Roughness from polish, grain, pores, moisture and handling, each at its own scale, with haze                |
|  [04]   | Painted-on damage               | Color changed without height     | Loss cut into height, with its broken face showing the body                                                 |
|  [05]   | Identical chips, holes and dots | One size and shape per cell      | Power-law sizes, facets or lobes, orientation, clustering, rare extremes and neighbors that overlap         |
|  [06]   | Independent maps                | A separate noise per channel     | One event read by every channel, so a rust pit is lower, rougher and darker together                        |
|  [07]   | Visible tiling                  | One frequency and a fixed period | Metric domain without a period, or a stochastic tiling that preserves the histogram                         |
|  [08]   | Straight, computer-drawn edges  | Analytic outline alone           | Tolerance per unit, wander, arris wear and material that crumbles at its own grain                          |
|  [09]   | Soft, melted detail             | Blurred masks and low octaves    | Crisp vein edges, broken arrises and cleavage, softened by the pixel's own footprint                        |
|  [10]   | Embossed or exaggerated look    | Height and contrast guessed      | Relief in meters and tone within the spread of measured samples. Polished marble is nearly flat             |

## [07]-[CONTROLS]

- State sizes in meters, angles in radians, abundance as area or volume fraction, and age as time or dose
- Give each stage one record. Expose spread beside the mean when the caller controls a population's variation
- Offer uniform and spatial values for local controls. Bind shared choices at the scale they govern
- Derive counts, search radii, filter widths and bounds from authored values
- Define presets beside their record in JSON. Use `base` for inherited values and reference measured constants unchanged
- Name a material for its substance and a preset for its variety, such as Calacatta or Nero Marquina for `marble`
- Keep defaults where a caller constructs the record, never inside the evaluation
