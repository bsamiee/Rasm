# [SURFACES]

Properties a surface carries, what each one means physically, and how a procedural material earns them.

## [01]-[PROPERTIES]

Names follow OpenPBR, which production renderers, MaterialX and USD share. A material states every property its substance has, and leaves the rest at a neutral value.

| [INDEX] | [PROPERTY]                                    | [UNIT_AND_RANGE]        | [MEANING_AND_DRIVER]                                                                                           |
| :-----: | :-------------------------------------------- | :---------------------- | :------------------------------------------------------------------------------------------------------------- |
|  [01]   | Base color                                    | Linear RGB, `0.02–0.9`  | Diffuse albedo, or a metal's reflectance at normal incidence, free of shading and highlights                   |
|  [02]   | Base weight                                   | `0–1`                   | Scales the base lobe. Cavities use occlusion, never this                                                       |
|  [03]   | Diffuse roughness                             | `0–1`                   | Flattens the diffuse falloff of dusty and porous bodies (plaster, clay, concrete, brick)                       |
|  [04]   | Metalness                                     | 0 or 1 per phase        | Conductor against dielectric. Fractions state coverage of 2 phases inside a pixel                              |
|  [05]   | Specular weight and color                     | `0–1`, RGB              | Edge tint of a metal, interface strength of a dielectric                                                       |
|  [06]   | Specular roughness                            | `0–1` perceptual        | Slope spread below the pixel. Varies wherever wear, moisture, oil, polish or grain vary                        |
|  [07]   | Anisotropy and tangent                        | `0–1`, unit direction   | Unequal slope spread along brushing, turning, fibers, wood grain and hair                                      |
|  [08]   | Specular IOR                                  | `1.3–2.5`               | Dielectric interface strength. Water 1.33, acrylic 1.49, glass 1.52, calcite 1.55, sapphire 1.77               |
|  [09]   | Conductor index and extinction                | Per band                | Measured metal color with its true grazing shift, in place of a picked base color                              |
|  [10]   | Transmission weight, color, depth             | `0–1`, RGB, meters      | Light through the body. Color is reached at the depth, so thickness tints glass, ice and gems                  |
|  [11]   | Transmission scatter and its anisotropy       | RGB, `−1–1`             | Cloudiness inside a clear body (ice, honey, jade, resin)                                                       |
|  [12]   | Dispersion                                    | Abbe number             | Wavelength spread of refraction in cut glass and gems                                                          |
|  [13]   | Subsurface weight, color, radius, scale       | `0–1`, RGB, meters, RGB | Light leaving beside where it entered. Marble, wax, skin, milk, leaves, porcelain, snow, plastics              |
|  [14]   | Coat weight, color, roughness, IOR, darkening | `0–1`, RGB              | Varnish, lacquer, glaze, water film. Darkening is internal reflection wetting the base                         |
|  [15]   | Coat normal and thickness                     | Unit, meters            | A coat levels the relief under it, pools in low places and thins on edges                                      |
|  [16]   | Fuzz weight, color, roughness                 | `0–1`, RGB              | Upright fibers and settled dust at grazing angles (velvet, felt, moss, neglected surfaces)                     |
|  [17]   | Thin film weight, thickness, IOR              | `0–1`, µm, `1–3`        | Interference of oxides, oil, soap, pearl, anodizing and heat tint                                              |
|  [18]   | Emission luminance and color                  | cd/m², RGB              | Lava, embers, screens, neon, phosphors. Blackbody temperature gives heat its color                             |
|  [19]   | Opacity and thin wall                         | `0–1`, switch           | Holes, frayed edges, mesh, leaves and paper                                                                    |
|  [20]   | Height                                        | Meters                  | Real displacement. Decides silhouette, contact, occlusion, where dirt collects and where wear cuts             |
|  [21]   | Normal and its residual                       | Unit direction          | Slope finer than the displaced mesh. Derived from the same height, never authored apart from it                |
|  [22]   | Slope variance                                | Squared slope           | Relief finer than a pixel, moved into roughness so distance neither sparkles nor turns glossy                  |
|  [23]   | Cavity, curvature, occlusion                  | Signed, `0–1`           | Derived from height at a stated radius. Drive dirt, wear, pooling and growth                                   |
|  [24]   | Phase and element identity                    | Integer                 | Which brick, board, chip or crystal, and which constituent. Lets a consumer recolor, remove or age one of them |

Bump, normal and displacement are one height signal split by scale: displacement holds what moves the silhouette, the normal holds what a mesh cannot, and slope variance holds what a pixel cannot.

## [02]-[FORMATION]

A surface is the record of what formed it. Each stage reads the state before it and writes a new state, so features line up the way they do in the world:
1. Body: constituents, their sizes and orientation (crystals, fibers, aggregate, bedding, grain), in a three-dimensional metric block
2. Making: what shaped it (cast, fired, extruded, sawn, split, turned, rolled, woven, hammered, polished), leaving tool relief in one direction
3. Assembly: units, joints, bond, tolerance, tilt, and stock drawn from the block so neighbors differ and no unit repeats
4. Damage: chips at arrises, cracks that branch and end on each other, spalls that show the body beneath
5. Chemistry: oxide, patina, efflorescence, carbonation and stain, growing from exposed or wet places outward
6. Deposition: dust on upward faces, dirt in cavities, runoff down the wall from a source, growth in shade
7. Wear: polish and loss on high places and edges, exposing earlier layers in reverse order
8. Moisture: darkened pores, a leveling film, puddles filled to one level

Stages are operators over one state record, so a material composes the ones it went through and a caller adds, reorders or removes one. Fresh brick, painted brick and burnt brick share a body and differ in their stages.

## [03]-[SCALE_LADDER]

Convincing surfaces hold structure at every distance. Give each octave of scale its own cause:

| [INDEX] | [SCALE]      | [CARRIES]                                                        |
| :-----: | :----------- | :--------------------------------------------------------------- |
|  [01]   | Over 1 m     | Batch, kiln, quarry bed and weather exposure, which break tiling |
|  [02]   | 10 cm to 1 m | Units, veins, folds, runoff, panels                              |
|  [03]   | 1 to 10 cm   | Chips, knots, aggregate, stains, hammer marks                    |
|  [04]   | 1 to 10 mm   | Pores, tool marks, cracks, fibers, crystals                      |
|  [05]   | 0.1 to 1 mm  | Grain, scratches, sand, weave                                    |
|  [06]   | Under 0.1 mm | Roughness, haze and sparkle, as a distribution of slopes         |

Evaluate a scale while the pixel resolves it, and hand its energy to the next statistic when it stops: height to normal, normal to slope variance, coverage to mean color.

## [04]-[FIDELITY]

| [INDEX] | [READS_AS_SYNTHETIC]            | [CAUSE]                          | [REBUILD]                                                                                                   |
| :-----: | :------------------------------ | :------------------------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Camouflage blotches of 2 colors | One thresholded noise as a mask  | Growth from sources through a reaction or transport field, with nucleation, fronts, halos and mixed phases  |
|  [02]   | Soft, wormy veins of even width | Warped sine or ridged noise      | Fracture sheets through a folded volume, with branching, tapering, offset, wall alteration and crossing age |
|  [03]   | Uniform plastic sheen           | Constant roughness               | Roughness from polish, grain, pores, moisture and handling, each at its own scale                           |
|  [04]   | Painted-on damage               | Color changed without height     | Loss cut into height first. Color, roughness and phase read from the layer it exposes                       |
|  [05]   | Identical chips, holes and dots | One size and shape per cell      | Power-law sizes, facets or lobes, orientation, clustering, and neighbors that overlap                       |
|  [06]   | Independent maps                | A separate noise per channel     | One state read by every channel, so a pit is dark, rough, low and dirty at once                             |
|  [07]   | Visible tiling                  | One frequency and a fixed period | Metric domain without a period, or a stochastic tiling that preserves the histogram                         |
|  [08]   | Straight, computer-drawn edges  | Analytic outline alone           | Tolerance per unit, wander, arris wear and material that crumbles at its own grain                          |
|  [09]   | Embossed look                   | Height amplitude guessed         | Relief in meters from measured material, checked against the size of the sample                             |
|  [10]   | Candy color                     | Palette picked by eye            | Pigment mixed by absorption and scattering, values from measured albedo, hue shifting with density          |

## [05]-[CONTROLS]

- State sizes in meters, angles in radians, abundance as area or volume fraction, and age as time or dose
- Give each stage one record. Give spread its own field beside each mean, as a population is the variety a caller tunes
- Accept a scalar or a spatial field for each control, so a caller paints exposure, age or density
- Derive counts, search radii, filter widths and bounds from authored values
- Name a material for its substance and a preset for its variety: `marble` with the values of Calacatta, Nero Marquina or Verde Alpi
- Keep defaults where a caller constructs the record, never inside the evaluation
- Expose the state a surface ends with (pores, moisture, oxide, wear, identity), so a later stage or another host continues from it
