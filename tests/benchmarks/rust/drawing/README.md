# [RASM_BENCH_DRAWING]

| [INDEX] | [DOMAIN]                       | [SCALES]                 | [REGIMES]                                                         |
| :-----: | :----------------------------- | :----------------------- | :---------------------------------------------------------------- |
|  [01]   | Hidden-line visibility         | 5,000 / 80,000 edges     | Sparse and high-overdraw façade elevations                        |
|  [02]   | Shadows                        | 50 / 500 bays            | Oblique sunlight projected onto receiver panels                   |
|  [03]   | Cleanup and region extraction  | 2,000 / 50,000 segments  | Exact and near-collinear or micro-gap inputs                      |
|  [04]   | Hatch clipping                 | 50 / 1,250 rooms         | Concave boundaries                                                |
|  [05]   | Dimension chains and schedules | 50 / 2,000 spans or rows | Spacious and tight dimensions; continuous and paginated schedules |

Criterion and Tango run all 24 workloads. The allocation and instruction-counter profiles cover the eight HLR and region-extraction cases, with retained bytes rejected on every allocation sample. Correctness checks compare analytic visibility, region areas, hatch segments, label masks, and schedule content. Segment and rectangle fingerprints require coordinates to be within the fixture's snapping tolerance before canonicalization. Text fixtures use embedded fonts instead of system font selection.
