# [SURFACES]

Properties a surface has, what each one means physically, and how a procedural material earns them.

## [01]-[PROPERTIES]

Names follow OpenPBR, which production renderers, MaterialX and USD share. A material states every property its substance has, and leaves the rest at a neutral value. Metalness, coat, fuzz and film weights are shares of area, never thickness or strength.

| [INDEX] | [PROPERTY]                         | [UNIT_AND_RANGE]            | [MEANING_AND_DRIVER]                                                                                     |
| :-----: | :--------------------------------- | :-------------------------- | :------------------------------------------------------------------------------------------------------- |
|  [01]   | Base color and weight              | Linear RGB, `0.02–0.95`     | Diffuse albedo of a dielectric, free of shading and highlights. Occlusion stays out of both              |
|  [02]   | Diffuse roughness                  | `0–1`                       | Flattens the diffuse falloff of dusty and porous bodies (plaster, clay, concrete, brick)                 |
|  [03]   | Metalness                          | 0 or 1 per constituent      | Conductor against dielectric. A fraction is the share of a pixel that metal covers                       |
|  [04]   | Metal color and edge tint          | RGB at 0° and 82°           | Reflectance of the metal facing and grazing, stored apart from base color so rust or dirt never grays it |
|  [05]   | Specular weight and color          | `0–1`, RGB                  | Strength and tint of a dielectric's reflection. A dull highlight is a rough one, not a weak one          |
|  [06]   | Specular IOR                       | `1.3–2.5`                   | Strength of the dielectric interface, reflecting `((n − 1) / (n + 1))²` head-on. Metals ignore it        |
|  [07]   | Roughness                          | `0–1`, GGX `α = r²`         | Slope spread below the pixel. Varies wherever wear, moisture, oil, polish or grain vary                  |
|  [08]   | Haze and its spread                | `0–1`, `0–1`                | Share of a second, wider lobe around a sharp core, as polished metal, lacquer and gloss stone show       |
|  [09]   | Anisotropy                         | Slope moment, 2 components  | `e (cos 2φ, sin 2φ)`, unequal slope spread along brushing, turning, fibers and wood grain                |
|  [10]   | Retroreflection                    | `0–1`                       | Share of the reflection returned to its source (glass beads in road paint, reflective sheeting)          |
|  [11]   | Transmission weight, color, depth  | `0–1`, RGB, meters          | Light through a clear body. Color is reached at the depth, so thickness tints glass, ice and gems        |
|  [12]   | Transmission scatter, dispersion   | RGB, `−1–1`, Abbe number    | Cloudiness of a clear body (ice, honey, jade) and its forward bias, then the color spread of gems        |
|  [13]   | Subsurface weight, color, radius   | `0–1`, RGB, meters per band | Light leaving beside where it entered. Radius is the mean free path, far shorter than a diffusion length |
|  [14]   | Coat weight, color, roughness, IOR | `0–1`, RGB                  | Varnish, lacquer, glaze, water. Color is the tint after passing in and out                               |
|  [15]   | Coat darkening                     | `0–1`                       | Darkening by light trapped under the coat. Base color stays that of the dry body                         |
|  [16]   | Coat height and thickness          | Meters                      | A coat levels the relief under it, pools in low places and thins on edges, so it has a normal of its own |
|  [17]   | Fuzz weight, color, roughness      | `0–1`, RGB                  | Fibers and dust at grazing angles. Low roughness is upright fiber (velvet, moss), high is settled dust   |
|  [18]   | Thin film weight, thickness, IOR   | `0–1`, µm, `1–3`            | Interference of oxides, oil, soap, pearl, anodizing and heat tint                                        |
|  [19]   | Emission luminance and color       | cd/m², RGB                  | Lava, embers, screens, neon, phosphors. Blackbody temperature gives heat its color                       |
|  [20]   | Opacity, thin wall                 | `0–1`, switch               | Holes, frayed edges and mesh, then sheets with no interior (leaves, paper, single panes)                 |
|  [21]   | Height and slope                   | Meters, meters per meter    | One signal. Height moves the silhouette and decides dirt and wear, slope lights relief no mesh resolves  |
|  [22]   | Slope variance                     | Squared slope               | Relief finer than a pixel. Light a roughness whose fourth power is `r⁴` plus the mean squared slope      |
|  [23]   | Element and constituent            | Integer                     | Which brick, board or crystal, and which substance (matrix, vein, chip, mortar), to recolor or age one   |

## [02]-[MEASURED_OPTICS]

Take optical values from published measurements and vary them within the spread of the substance. Colors are linear Rec.709:

| [INDEX] | [QUANTITY]            | [MEASURED]                                                                                                                         |
| :-----: | :-------------------- | :--------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Metal color           | Aluminium `0.91 0.92 0.92`, iron `0.53 0.51 0.49`, copper `1.05 0.69 0.56`, gold `1.05 0.78 0.34`                                  |
|  [02]   | Diffuse albedo        | Snow `0.95`, white marble `0.83 0.79 0.68`, paving concrete `0.35 0.33 0.29`, red brick `0.21 0.07 0.04`, asphalt `0.09 0.07 0.05` |
|  [03]   | IOR and Abbe number   | Water 1.333 and 56, acrylic 1.49 and 58, window glass 1.52 and 64, sapphire 1.77 and 72, diamond 2.42 and 55                       |
|  [04]   | Mean free path, mm    | Marble `0.46 0.38 0.33`, whole milk `0.39 0.31 0.26`, skin `1.3 0.95 0.67`                                                         |
|  [05]   | Roughness of one lobe | Polished metal 0.05–0.15, gloss stone and plastic 0.09–0.19, varnished wood 0.31–0.51, matte paint 0.37–0.72, cloth 0.51–0.92      |
|  [06]   | Film thickness, µm    | Anodized titanium 0.02–0.3, nacre 0.2–0.7, soap 0.01–1                                                                             |

- Compute gold and copper in a wider gamut (ACEScg), as both exceed 1 in Rec.709 red
- Take index and extinction per band for a metal under a thin film, as reflectance alone loses the phase that colors the film
- Give a polished surface a core and a haze, as one lobe has to choose between its sharp highlight and the glow around it
- Mix pigments by absorption and scattering, so hue shifts with density as it does in fired clay, dye and paint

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
- Carry height with its exact slope through every stage. Differencing neighbors at the end reruns all stages and rounds off arrises
- Cut loss into height first, then read color, roughness and constituent from the layer it exposes
- Leave later stages what they need (pores, moisture, oxide, deposit, wear, distance to the unit's edge)
- Run whatever reads neighbors as passes over the relief between groups of stages, and hand later stages the results as fields
- Such passes give sky exposure with its bent normal, curvature at a stated radius, regions, runoff, erosion, loose matter and standing water

## [04]-[MIXING]

Where substances share a pixel, the mixed record must reflect what each would reflect lit apart. Weight each property by the light it governs:

| [INDEX] | [PROPERTY]                   | [AVERAGE]                                                                                   |
| :-----: | :--------------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Every share                  | Area times opacity, so the unused color of a hole never bleeds into its edge                |
|  [02]   | Color of a lobe              | Color times weight by the area that has the lobe. Metal and dielectric colors average apart |
|  [03]   | Roughness                    | `r⁴`, by reflected light. Lobes too far apart for one stay a core and a haze                |
|  [04]   | Anisotropy                   | Slope moment by its share of `r⁴`, so crossed directions cancel to round                    |
|  [05]   | IOR                          | Reflectance head-on, turned back into an index                                              |
|  [06]   | Transmission color           | Extinction per meter, `−ln(color) / depth`                                                  |
|  [07]   | Coat, film and fuzz values   | By the area each layer covers, so 100 µm of lacquer over half a pixel stays 100 µm          |
|  [08]   | Films of different thickness | No average exists, as interference is not linear. Light each film and mix the results       |
|  [09]   | Element and constituent      | The larger share wins                                                                       |

- Light metal and dielectric apart where a renderer takes one base color, and mix the lit results by metalness

## [05]-[SCALES]

Convincing surfaces hold structure at all four scales at once, each from its own cause. Synthetic ones have a single scale:

| [INDEX] | [SCALE]               | [STRUCTURE]                                                                             |
| :-----: | :-------------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | Wall, over 1 m        | Batch, kiln, quarry bed, runoff and weather exposure, which break tiling                |
|  [02]   | Unit, 1 cm to 1 m     | Bricks, boards, veins, folds, knots, chips, stains and hammer marks                     |
|  [03]   | Grain, 0.5 mm to 1 cm | Aggregate, crystals, fibers, weave, tool marks and cracks                               |
|  [04]   | Pore, under 0.5 mm    | Pores, sand, scratches and dust, seen as shape up close and as a slope spread from afar |

Evaluate a scale while the pixel resolves it, and hand its energy to the next statistic when it stops: height to normal, normal to slope variance, coverage to mean color.

## [06]-[FIDELITY]

| [INDEX] | [READS_AS_SYNTHETIC]            | [CAUSE]                          | [REBUILD]                                                                                                   |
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
- Give each stage one record. Give spread its own field beside each mean, as a population is the variety a caller tunes
- Accept a scalar or a spatial field for each control, so a caller paints exposure, age or density
- Derive counts, search radii, filter widths and bounds from authored values
- State presets in a JSON document beside the header of their record, each holding a `base` and what departs from it, and let the listing check limits
- Name a material for its substance and a preset for its variety: `marble` with the values of Calacatta, Nero Marquina or Verde Alpi
- Keep defaults where a caller constructs the record, never inside the evaluation
