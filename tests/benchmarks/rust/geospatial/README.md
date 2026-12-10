# [GEOSPATIAL_BENCHMARKS]

| [TARGET] | [EASY] | [HARD] | [ORACLE] |
| --- | --- | --- | --- |
| `solar_geometry` | Aggregate annual Perez sky, open 1,000-sensor field | 8,760 refined hourly sky columns, 50,000 sensors above and below an opaque canopy | Conservation of annual direct and diffuse horizontal energy; analytic canopy screening |
| `weather` | 8,760 sparse EPW rows, 720 comfort samples, 100 sites × 24 GRIB2 leads | 8,760 populated EPW rows, 8,760 comfort samples, 1,000 sites × 168 GRIB2 leads | Exact decoded row digest, published UTCI/ISO 7730 reference values and PPD equation, bilinear reproduction of an affine temperature field |
| `site` | 10,000 near-equator WGS84/UTM and local-frame points | 1,000,000 points, including UTM zone edges and high latitudes; rotated local frame | Standard UTM origin and round-trip error below 1 μm, independent central-meridian frame calculation |

The EPW is a deterministic, complete-format synthetic climate, not an observed meteorological year. GRIB2 messages contain packed temperature grids with an affine analytic field. Both are generated outside measurement.

Annual sensor irradiation uses a duration-weighted annual sky column and all individual direct-beam positions. This preserves the annual energy integral without allocating a 50,000 × 8,760 sensor-hour result matrix. The hourly dome benchmark independently exercises all 8,760 columns.

The wall-time executables use Criterion without allocator interception. The same scenarios are used by the moving-reallocation `alloc` and Darwin `counters` executables; all native reports include verified output digests and allocation samples reject retained bytes. The Tango `paired` executable focuses on the 10,000-point coordinate and local-frame kernels and the 720-sample comfort sweep.
