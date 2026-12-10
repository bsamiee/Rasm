# [GEOSPATIAL_BENCHMARKS]

| [TARGET] | [EASY] | [HARD] | [ORACLE] |
| --- | --- | --- | --- |
| `solar_geometry` | Aggregate annual Perez sky; open 1,000- and 50,000-sensor fields | 8,760 refined hourly sky columns; both sensor scales above and below an opaque canopy | Per-column diffuse/ground conservation, duration and direct-beam direction/energy checks; analytic canopy screening |
| `weather` | 8,760 sparse EPW rows, temperate comfort sweeps, 16 × 16 GRIB2 grid | 8,760 populated EPW rows, wider comfort sweeps, 64 × 64 GRIB2 grid | All hourly numeric fields and exact timestamps, published hot/cold UTCI and ISO 7730 controls + PPD equation, bilinear reproduction of an affine temperature field with distinct latitude/longitude gradients |
| `site` | Near-equator WGS84/UTM and unrotated local frame at 10,000 and 1,000,000 points | Zone edges and high latitudes; rotated local frame at both scales | Standard UTM origin and differential scale, round-trip error below 1 μm, independent central-meridian frame calculation |

Both comfort regimes use 720 and 8,760 samples; both GRIB2 regimes interpolate 100 sites × 24 leads and 1,000 sites × 168 leads. The EPW is a deterministic, complete-format synthetic climate, not an observed meteorological year. GRIB2 messages contain binary-scaled packed temperature grids with distinct affine latitude and longitude gradients. Both are generated outside measurement.

Annual sensor irradiation uses a duration-weighted annual sky column and all individual direct-beam positions. This preserves the annual energy integral without allocating a 50,000 × 8,760 sensor-hour result matrix. The refined hourly dome benchmark independently exercises all 8,760 columns, verifying each group against source irradiance and the public solar-position calculation. It validates the sky matrix and exposure integration, not an independent ephemeris.

The wall-time executables use Criterion without allocator interception. The same scenarios are used by the moving-reallocation `alloc` and Darwin `counters` executables; all native reports include verified output digests and allocation samples reject retained bytes. The Tango `paired` executable covers both regimes of the 10,000-point coordinate and local-frame kernels and the 720-sample comfort sweep.
