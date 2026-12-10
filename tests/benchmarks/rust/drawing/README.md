# [RASM_BENCH_DRAWING]

| Domain | Scales | Regimes |
| --- | --- | --- |
| Hidden-line visibility | 5,000 / 80,000 edges | Sparse and high-overdraw façade elevations |
| Shadows | 50 / 500 bays | Oblique sunlight projected onto receiver panels |
| Cleanup and region extraction | 2,000 / 50,000 segments | Exact and near-collinear or micro-gap inputs |
| Hatch clipping | 50 / 1,250 rooms | Concave boundaries |
| Dimension chains and schedules | 50 / 2,000 spans or rows | Spacious and tight dimensions; continuous and paginated schedules |

Criterion and Tango run every workload. The allocation and instruction-counter profiles measure HLR and region extraction. Correctness checks compare analytic visibility, region areas, hatch segments, label masks, and schedule content. Text fixtures use embedded fonts instead of system font selection.
