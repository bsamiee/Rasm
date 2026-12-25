# [APPEARANCE]

## [01]-[CONTROLS]

Group settings by what a caller changes together. A preset is a set of values for the same operation. Adding a preset adds no shader entry point.

- Set units, neutral values, and finite domains where callers construct settings
- Separate geometry, placement, material, lighting, and motion when editing one leaves the others unchanged
- Derive pixel dimensions from the active viewport and physical coefficients from authored quantities or material properties
- Carry authored fields through a named layout to their use in shading, sampling, or composition
- Supply an editable response curve when a value changes how an effect responds to position, luminance, or time
- Keep display exposure, light intensity, and geometric coverage independent when they act at different stages
- Apply a quality budget to sample counts and resolution, as one scaling radii or distances changes an effect's look on battery
- Bind values that change during interaction as uniforms, per-element data, or textures according to their rate of variation
- Put algorithm choices that change resources or execution stages in the pass that selects their pipeline

## [02]-[DISTRIBUTIONS]

Define a domain before generating candidates. State what controls candidate spacing, what selects candidates, and what changes the appearance of a selected candidate.

- Compute expected population from candidate density and the integral of occupancy over the authored domain
- Generate an explicit population for exact counts and choose its feasible extent and spacing together
- Use a minimum-distance placement algorithm for hard spacing guarantees, including across neighboring tiles
- Assign stable identities in domain coordinates and include the period or cohort when populations renew
- Derive independent draws for occupancy, displacement, radius, radiance, and color from stable identities
- Thin a population by comparing its stable ranks with a varying threshold, preserving surviving identities and radiance
- Apply low-frequency clustering to local occupancy or placement, with cluster scale separate from the spacing of members
- Use independent radius and gain ranges when depth falloff is shared, and correlate draws only where the model calls for it
- Derive radius and intensity bounds from each distribution endpoint and use them in both culling and evaluation

Radius variation in octaves scales a radius by `exp2(mix(lower, upper, draw))`. Exposure variation in stops uses the same formula for radiance but takes its own draw. The upper endpoint expands the support bound before the renderer selects candidate sites.

## [03]-[FOOTPRINT]

Map position and footprint through the same transform. A pixel is an area in the sampled domain even when its center is represented by one coordinate. Derive transform columns from neighboring sample positions for perspective or nonlinear mappings.

```metal
static inline auto pixel_half_extent(const metal::float2x2 jacobian) -> float2 {
    return 0.5F * (metal::abs(jacobian[0]) + metal::abs(jacobian[1]));
}
```

Jacobian columns give the local change in sample coordinates per output pixel. The result bounds a transformed pixel along each sample axis. Use that bound for culling and use the full footprint for anisotropic filtering.

- Compute fragment derivatives before divergent evaluation and supply explicit footprints to compute kernels
- Map texel centers through subregion transforms and carry the valid rectangle of a shared texture separately from its allocation extent
- Derive read extent from displacement, filter radius, and transformed pixel width over the entire operation
- Give profiles with infinite support a finite cutoff from an authored extent or a residual energy bound
- Bound a trail using its swept shape over the shutter interval and include that bound in tile binning and drawing
- Derive SwiftUI layer sample offsets in view points from actual layer reads, including coverage evaluated away from the destination
- For cached field samples, derive padding from their query bounds and resolution from field bandwidth
- Sample the source before evaluating nonlinear coverage when filtering a precomputed mask changes contact, thresholding, or membership
- Filter premultiplied linear color by area and reduce depth, signed distances, or coverage using the statistic their consumer reads
- Integrate unresolved luminous points over pixel footprints or preserve their integrated energy as the filter radius increases

## [04]-[LIGHT]

Represent emitted radiance, transmittance, and geometric coverage as distinct quantities until composition.

- Convert authored colors to the working gamut before interpolation and apply transfer functions at texture and display boundaries
- Normalize blur, shutter, and point-spread weights when an operation preserves energy
- Derive dielectric reflectance from refractive index and absorption from optical depth when the authored material is physical
- Use a first-hit predicate for opaque visibility and accumulate transmittance along the ray when materials transmit light
- Support directional or wavelength-dependent response through shaped coefficients or a palette with an independent selection distribution
- Keep radiance and accumulators wide enough to preserve highlights until exposure and display mapping
- Make blend and attachment formats agree with the meaning of alpha, including operations that emit light at zero coverage
- Give broad glow and sharp emissive cores independent filter support when they need different sampling rates

## [05]-[MATERIALS]

Build a material from a reference of known physical size, in the order it formed:
1. Read the reference before writing: feature sizes and their spread, relief depth, mean tone and its variation, and which marks belong to one event
2. Take color, index, free path, and roughness from published measurements, and vary them within the spread of the substance
3. List the stages that formed it, and mark each stage that reads neighbors as a pass over the relief
4. Build height alone and light it gray at a grazing angle. Shape that fails there stays wrong under any color
5. Derive color, roughness, moisture, and constituent from the same stages, then add films and deposits
6. Render beside the reference at one metric scale under one light: a whole wall, a grazing view, and a close-up
7. Fix the scale that reads as synthetic first, and match the reference's spread before adding contrast

- Reach a variety through values alone. Varieties needing a branch show a parameter the stage lacks
- Tile the result over a wall many times its period and look from afar, where a repeat shows first
- Move each control to its limits. A material that breaks there has wrong limits or lost a dependence between controls
## [06]-[TIME]

Use elapsed scene time for authored motion, frame duration for integration, and jitter for sampling. Keep input time and distribution identities independent for a static field.

- Convert shutter duration and motion into support in the same coordinates used to sample the moving shape
- Derive global phase within its period before narrowing time when an unbounded counter would stop changing at frame precision
- Reproject history from current samples into previous content coordinates and account for motion of the field as well as the camera
- Reject history at disocclusions and reset it when the projection or scene continuity changes
- Hold flicker, strobes, and lightning steady under the system setting against flashing (`accessibilityDimFlashingLights`)
- Clamp reused history against the current neighborhood in a compatible linear domain when lighting or coverage changes
- Rotate history after its producing submission commits and invalidate history from a failed submission

## [07]-[ENTRY_POINTS]

Choose execution from the operation’s work unit and resources. Share the appearance function when entry points expose the same visual contract.

| [INDEX] | [WORK]                      | [ENTRY_POINT]                           |
| :-----: | :-------------------------- | :-------------------------------------- |
|  [01]   | One layer, bounded sampling | Stitchable view function                |
|  [02]   | Independent output samples  | Compute dispatch                        |
|  [03]   | Finite sparse primitives    | Instanced draw with analytic coverage   |
|  [04]   | Variable geometry per group | Mesh pipeline with bounded output       |
|  [05]   | Visibility through geometry | Ray queries or linked intersection code |
|  [06]   | Reused filter neighborhoods | Cooperative compute tile                |
|  [07]   | Tile-local compositing      | Framebuffer fetch or imageblock         |

- Keep picking, draw extent, filter support, and depth order consistent with rendered geometry
- Use native indirect arguments for a GPU-produced count and order work explicitly when transparency requires ordered composition
- Keep a read-only source and distinct destination when the operation samples neighbors that it overwrites
- Carry each independent mask as its own resource or pack distinct channels with declared transforms under a one-image host limit
- Use a renderer with separate bindings when inputs need distinct image formats, sampling regions, or lifetimes that packing would change
- Provide prepared resources with their device, extent, and usage, including shader-visible handles declared as pass dependencies
- Choose the least expensive path preserving coverage, radiance, and temporal semantics under the device and effect budget
