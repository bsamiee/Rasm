# [RUST_BENCHMARKS]

Rust suites under `tests/benchmarks/rust/` hand one list of cases to every profile of harness `rasm-bench`. Use `docs/benchmarks/gate.md` for configurations and metric names.

## [01]-[PACKAGES]

| [INDEX] | [PROFILE]      | [PACKAGE]       | [METRICS]                                                                      |
| :-----: | :------------- | :-------------- | :----------------------------------------------------------------------------- |
|  [01]   | `timing`       | `criterion`     | `wall_ns`                                                                      |
|  [02]   | `counters`     | Kernel counters | `instructions`, `cycles`, `energy_nj` (macOS), `cache_misses`, `branch_misses` |
|  [03]   | `instructions` | `gungraun`      | `instructions` under Callgrind, outside macOS                                  |
|  [04]   | `smoke`        | `rasm-bench`    | `wall_ns` of one call                                                          |

Rejected packages:

| [INDEX] | [PACKAGE]                   | [REASON]                                                                     |
| :-----: | :-------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `divan`                     | No machine-readable output                                                   |
|  [02]   | `codspeed-*-compat`         | Older Criterion, with verdicts in its vendor's service                       |
|  [03]   | `iai`, `iai-callgrind`      | Superseded by `gungraun`                                                     |
|  [04]   | `dhat`                      | Global lock and backtrace per allocation                                     |
|  [05]   | `darwin-kperf`              | Private framework needing root                                               |
|  [06]   | `stats_alloc`, `peak_alloc` | Peak or counts missing                                                       |
|  [07]   | Tool baselines              | `--save-baseline` of Criterion and `gungraun`, as the merge base is the base |

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/rust/<category>/
│   ├── Cargo.toml            # rasm-bench-<category>, one [[bench]] per profile, harness = false
│   ├── <profile>.rs          # mod workloads, one driver call
│   ├── workloads.rs          # cases() chaining the workloads
│   ├── workloads/<area>.rs   # Cases for one capability
│   └── fixtures/             # Public files a format reads
└── support/rust/bench/       # rasm-bench: cases, drivers, counters, smoke, reports
```

Suites group workloads by domain. Graph dependencies, layout and network analysis share the mathematics suite, with separate inputs and case names. A workload can target a module in a library, such as drawing views or the CLI's process operations.

- `[[bench]]` names select their profile, and any other name runs as `timing`
- Products (`derang`, `muxer`) join the category of the library they drive through artifact dependencies, with `metadata.nx.host` set
- Case ids take `<operation>/<regime>/<size>` in lowercase words joined by `-` (`mesh-boolean/coplanar/49152-triangles`)
- Every profile reports the same id, and drivers refuse a repeated one

## [03]-[CASES]

`Case` constructors take input points, a label, `input`, `run`, and `check`, named for what `run` does to its input:

| [INDEX] | [CONSTRUCTOR]                                    | [MEASURES]                                             |
| :-----: | :----------------------------------------------- | :----------------------------------------------------- |
|  [01]   | `new`                                            | Call reading a shared input                            |
|  [02]   | `mutating`, `stateful`                           | Call changing a fresh copy, or state kept across calls |
|  [03]   | `per_call`, `consumed_per_call`, `warm_per_call` | Call needing new state each time                       |
|  [04]   | `awaited`, `awaited_per_call`                    | Future on a runtime                                    |

- `check` digests output facts or returns `Refused`, before and after each series
- `pooled` marks parallel cases, which skip the 98% performance core floor
- Seeded inputs use `ChaCha8Rng`, as `StdRng` can change its stream in any `rand` release
- Allocation counts a path promises are assertions in an `allocation` target of its `tests/libs/rust` suite, under `rasm_testing::CountingAlloc`

## [04]-[RUNS]

`@rasm/nx-rust` infers `bench` for packages holding a profile, each profile a configuration:
- Timing runs Criterion rounds alternating with the merge base, with `counters` on macOS and `instructions` on Linux
- `-c <profile>` runs one profile, and each run writes one report per target, `<outputDir>/<target>.json`
- Merge-base builds share the workspace's Cargo build directory, so registry crates compile once
- `instructions` need Valgrind and `gungraun-runner` at the version `Cargo.lock` holds, both in the default shell on Linux
- `counters` need a host with hardware counters, with `kernel.perf_event_paranoid` at 2 or below on Linux
- `derang` and `muxer` cases run their product as a child process, which counters and Callgrind leave out, so `wall_ns` alone moves

## [05]-[SUITES]

Each case group names the production change that turns it red and the metric that change moves first:
- `derang` `breakpoint-edit`: breakpoints answer skips the `rasm_mcp::Report` budget and sends one row per held breakpoint (`wall_ns`)
- `mcp` `hub-request`: `Instrumentation::finish` builds the operation `Histogram` per request in place of its `LazyLock` (`instructions`)
- `mcp` `report-layout`: `report::print` formats every row before the budget cuts them (`instructions`)
- `mcp` `tool-arguments`: `ToolRoute` closure compiles `jsonschema::validator_for` per call in place of once per declaration (`instructions`)
- `mcp_muxer` `muxer-relay`: `Relay::forward` admits a call only while `State::calls` is empty, serializing calls per upstream (`wall_ns`)
- `arrow` `parquet-write`: `storage::write` pushes rows into the `ArrayBuilder` one record at a time in place of `extend` per chunk (`instructions`)
- `arrow` `parquet-scan`: `conformed` casts every column of every batch, dropping the same-type shortcut (`instructions`)
- `arrow` `parquet-lookup`: `storage::lookup` stops pruning pages by page-index bounds and decodes each page of a kept row group (`instructions`)
- `arrow` `batch-decode`: `conformed` copies every `LargeList` through `take()`, dropping the `whole()` check (`instructions`)
- `pdf` `pdf-author`: `content::glyphs` calls `krilla::Font::new_variable` per `GlyphRun`, skipping the `Drawing::faces` cache (`instructions`)
- `pdf` `pdf-render`: `proofs::render` creates a `RenderCache` per tile in place of once per page (`instructions`)
- `pdf` `pdf-paths`: `extraction::paths` reparses `layers::groups` inside the per-page closure (`instructions`)
- `pdf` `pdf-text`: `extraction::extract` opens the document through `crate::engine` per page (`instructions`)
- `pdf` `pdf-edit assemble`: `assembly::placed` walks shared fonts and resources again for each page (`instructions`)
- `pdf` `pdf-edit overlay`: `overlay::repainted` builds the color space map per operator in place of once per content stream (`instructions`)
- `pdf` `pdf-edit set-fields`: `revised` writes every edited page dictionary, unchanged or not (`instructions`)
- `typst` `typst-compile`: `World::source` parses a new `Source` per call, skipping the `FileStore` cache (`instructions`)
- `typst` `typst-records`: `compile_records` builds a `FileStore` per record in place of sharing the project files (`instructions`)
- `typst` `typst-export`: `export::paged` renders changed pages sequentially in place of `into_par_iter` (`wall_ns`)
- `typst` `typst-diagrams`: `diagrams::compile` renders every Mermaid block again in each fixpoint round (`instructions`)
- `workbooks` `workbook-records`: `reading::records` sends every cell through `crate::value`, dropping the date cell filter (`instructions`)
- `workbooks` `workbook-recalculate`: styles patch in `recalculate` deflates every part again in place of `raw_copy_file` (`instructions`)
- `workbooks` `workbook-write`: `writing::block` runs `crate::values` again for the write pass (`instructions`)
- `workbooks` `workbook-fill`: `templates::fill` calls `insert_new_row` once per added row (`instructions`)
- `drafting` `typeset`: `Typesetter::typeset` builds a parley layout context per call in place of reusing its own (`instructions`)
- `drafting` `glyph-outline`: `Typesetter::shape` rebuilds the skrifa instance and `ScalerFont` per glyph (`instructions`)
- `drafting` `annotation`: `draw` merges label masks with one `regions::boolean` per mask (`instructions`)
- `drafting` `notation`: `notation::rounded` keeps full mantissas through `Decimal::from_f64_retain` (`instructions`)
- `drafting` `sheet-compose`: `compose` clips each layer twice, dropping the shared print and view trim shortcut (`instructions`)
- `drawing` `coincident`: `cleanup::coincident` tests every piece pair in place of the sweep `Intersections` (`instructions`)
- `drawing` `chain`: `cleanup::chain` scans all free segments in place of `BallTree::within_radius` (`instructions`)
- `drawing` `clip`: `cleanup::clip` flattens the region per stroke in place of once per call (`instructions`)
- `drawing` `hatch`: `hatches::expand` clips each row alone in place of one clip per family (`instructions`)
- `drawing` `region-offset`: `regions::offset` strokes and unions one contour at a time (`instructions`)
- `drawing` `stroke-dash`: `strokes::phases` clones every subpath before dashing (`instructions`)
- `drawing` `drawing-transform`: `Region::transform` rebuilds the topology per contour in place of mapping its path (`instructions`)
- `views` `hidden-line`: `visibility::lines` checks each segment against every contour in place of the contour `Bvh` (`instructions`)
- `views` `view-strokes`: `cleanup::coincident` loses `unique_by` on candidate pairs and reruns `overlap` per hit (`instructions`)
- `views` `visible-faces`: `faces::visible` locates CDT points with `LastUsedVertexHintGenerator` (`instructions`)
- `views` `shadows`: `shadows` outlines the viewer frame again when the view is not seamed (`instructions`)
- `views` `sections`: `sections` runs `regions::boolean` per cap triangle in place of once per body (`instructions`)
- `form_finding` `relaxation`: `relaxation::equilibrium` drops the kinetic damping reset (`instructions`)
- `form_finding` `force-density`: `densities::solved` rebuilds the symbolic LU per call (`instructions`)
- `form_finding` `inverse-form`: `goals::optima` takes finite differences in place of the adjoint gradient (`instructions`)
- `implicit_modeling` `sdf-sample`: `evaluate` builds a `ShapeBulkEval` per chunk (`map` in place of `map_init`) (`instructions`)
- `implicit_modeling` `dual-contour`: interval pass in `meshing::mesh` subdivides straddling cells to leaf depth (`instructions`)
- `implicit_modeling` `interval-bounds`: `bounds` evaluates straddling cells already inside the enclosure (`instructions`)
- `implicit_modeling` `surface-project`: `project` samples every point per Newton step, not only active ones (`instructions`)
- `mesh` `mesh-boolean`: `Solid::checked` runs the nesting check on every boolean result (`instructions`)
- `mesh` `mesh-import`: `Solid::new` sends unrepaired imports through the robust rebuild path (`instructions`)
- `mesh` `minkowski`: `booleans::minkowski` always runs `rebuild_with_rule`, not only on self-intersection (`instructions`)
- `mesh` `mesh-reduce`: pinched edge pass in `reduction::reduce` scans or sorts per edge (`instructions`)
- `mesh` `mesh-refine`: `refinement::refine` smooths the divided mesh in place of the coarse one (`instructions`)
- `mesh` `mesh-section`: `sections::contours` transforms the solid into plane space per contour (`instructions`)
- `mesh` `curvature`: `measures::curvature` rebuilds the merge or degree map per vertex (`instructions`)
- `mesh` `shell-decompose`: `decompose` rebuilds the `WindingIndex` per void probe, dropping its cache and box prefilter (`instructions`)
- `planar_geometry` `polyline-boolean`: `checked` scans all segment pairs in place of the spatial index (`instructions`)
- `planar_geometry` `region-offset`: `offsets::offset` drops `aabb_index` or turns on self-intersection handling (`instructions`)
- `planar_geometry` `segment-intersections`: `paths::along` sums segment lengths per station in place of `Polyline::lengths` (`instructions`)
- `planar_geometry` `cdt`: `Triangulation::new` inserts vertices and constraints one at a time in place of `try_bulk_load_cdt` (`instructions`)
- `planar_geometry` `voronoi`: `cells::voronoi` clips each cell against every body in place of the index hits (`instructions`)
- `proximity` `bvh-refit`: `Assembly::place` rebuilds the tree in place of partial update, refit, and incremental optimization (`instructions`)
- `proximity` `ray-hits`: `rays::hits` stops bounding node cost by `cast_ray` and tests every leaf (`instructions`)
- `proximity` `ray-occluded`: `rays::occluded` drops the leaf `intersects_local_ray` test (`instructions`)
- `proximity` `clash`: `pairs::clashes` filters pair order after `query::contact`, computing each pair twice (`instructions`)
- `proximity` `point-project`: `distances::project` drops the box distance lower bound (`instructions`)
- `proximity` `point-contain`: `containing` ignores the tolerance in its leaf test (`instructions`)
- `proximity` `kd-build`: `Cloud::new` builds the kd-tree on one thread (`wall_ns`)
- `proximity` `point-cloud`: `points::normals` solves each neighborhood on one thread (`wall_ns`)
- `proximity` `icp`: plane `register` reruns neighbor search and normals per pair each iteration, skipping its cache (`instructions`)
- `site` `scale-factors`: `Crs::factors` builds its projections and `Distortion` per grid point (`instructions`)
- `site` `survey`: `measure` builds `Geodesic::wgs84()` per course (`instructions`)
- `solar` `incidence`: `Occlusion::incidence` allocates its array row-major, striding each column write (`cycles`)
- `solar` `sky-view`: `Occlusion::exposed` casting `rays::crossings` in place of any-hit `rays::occluded` (`instructions`)
- `solar` `solar-envelope`: `envelope` bulk-loads the edge `RTree` per cell in place of once per heading (`instructions`)
- `solar` `sunlit-sampling`: `events::sampled` scans lit windows from the start in place of `partition_point` (`instructions`)
- `weather` `sky-matrix`: `sky::matrix` allocates radiance row-major, striding each hour column (`cycles`)
- `weather` `irradiance`: `Occlusion::exposed` casts back-facing rays with a full reach (`instructions`)
- `weather` `epw-read`: `epw::read` dates each row through a time zone lookup in place of the fixed offset (`instructions`)
- `weather` `epw-write`: `epw::write` checks steps and dates rows through the time zone (`instructions`)
- `weather` `typical-year`: `Hours::typical` ranks daily means by linear count in place of `partition_point` (`instructions`)
- `weather` `grib-sample`: `gridded::read` rebuilds the `SamplingGrid` per message, skipping its cache (`instructions`)
- `dependencies` `connect`: `connect` copies the acyclic trial graph per inserted edge in place of once per batch (`instructions`)
- `dependencies` `invalidation`: `propagate` walks downstream again per node in place of reading its visit map (`instructions`)
- `dependencies` `transitive-reduction`: `redundant` scans every reduction edge in place of `contains_edge` (`instructions`)
- `dependencies` `critical-path`: `schedule` scans all relationships per node for free float (`instructions`)
- `dependencies` `condensation`: `cycles::condensed` adds edges one `try_add_edge` at a time in place of `Acyclic::try_from` (`instructions`)
- `dependencies` `tear`: `cycles::tear` runs a fresh reachability search per edge in place of incremental `try_add_edge` (`instructions`)
- `layout` `layered-layout`: `layered::layout` scans nodes per routed edge in place of the frames map (`instructions`)
- `layout` `force-layout`: `force::layout` searches leaves linearly in place of the position map (`instructions`)
- `layout` `layout-export`: `export::dot` runs `inv_arclen` on every segment, dropping the end shortcuts (`instructions`)
- `networks` `centrality`: `geodesic` allocates totals per origin in place of reusing fold accumulators (`instructions`)
- `networks` `catchment`: `paths::search` scans all settled labels for domination in place of the per-node arrivals (`instructions`)
- `networks` `route`: `route` scans every edge per hop in place of `graph.edges(from)` (`instructions`)
- `networks` `max-flow`: `flows::Capacity` arithmetic validates each residual update (`instructions`)
- `bcf` `bcf-read`: `read` scans archive names linearly in place of the keyed map (`instructions`)
- `bcf` `bcf-write`: `write` checks duplicate entries by scanning written pairs (`instructions`)
- `bcf` `bcf-merge`: `merge` replaces held topics with `shift_remove_full` (`instructions`)
- `dwg` `dwg-linework`: `linework::projected` pushes one layer per entity in place of merging runs (`instructions`)
- `dwg` `dwg-layouts`: `linework::projected` deep-copies model entities per viewport in place of `get_entity_arc` (`instructions`)
- `dwg` `dwg-drawing`: `linework::written` clones and replaces the DXF layer per element (`instructions`)
- `ifc` `ifcx-read`: `Path::from_str` allocates a `String` and `Arc<str>` per segment (`instructions`)
- `ifc` `ifcx-compose`: `compose_partial` holds a second `Arc` to the root, so `make_mut` copies the path per node (`instructions`)
- `ifc` `ifcx-relations`: `spatial::relations` decodes each child class again in place of the classified map (`instructions`)
- `ifc` `ifcx-diff`: `edits::diff` clones every restated value before comparing (`instructions`)
- `ifc` `ifcx-merge`: `edits::merge` finds nodes by linear scan in place of the flattened maps (`instructions`)
- `ifc` `ifcx-instances`: `schemas::record` decodes meshes through a `serde_json::to_value` round trip (`instructions`)
- `ifc` `alignment-project`: `Alignment::samples` steps at the chord sagitta, multiplying `frame()` calls (`instructions`)
- `http` `serve`: `serve` wraps every exact-size body in a stream, dropping the `size_hint` guard (`wall_ns`)
- `dynamic_simulation` `ode`: `assign` rebuilds the sparse Jacobian from triplets per evaluation (`instructions`)
- `dynamic_simulation` `ode-gradient`: `Free::sens_mul_inplace` balancing twice, or the adjoint assembling stiffness per call (`instructions`)
- `dynamic_simulation` `ode-sweep`: `ode::sweep` solves parameter columns sequentially (`wall_ns`)
- `dynamic_simulation` `steady-state`: `lumped::steady` uses a dense LU in place of `sp_cholesky` (`instructions`)
- `dynamic_simulation` `cosimulation`: `master::trajectory` rebuilds coupling lists per communication step (`instructions`)
- `dynamic_simulation` `master`: `cosimulation::grouped` makes one FMI call per value reference in place of per type (`instructions`)
- `dynamic_simulation` `rhs`: `Scratch::conduct` materializes the transposed incidence per call (`instructions`)
- `numerical_analysis` `spline-fit`: `splines::grid` recomputes widths and secants per slope window (`instructions`)
- `numerical_analysis` `spline-evaluate`: `splines::evaluate` finds pieces by linear scan in place of `partition_point` (`instructions`)
- `numerical_analysis` `roots`: `roots::bracketed` hands `Toms748Root` a ULP tolerance in place of the caller's (`instructions`)
- `numerical_analysis` `quadrature`: `quadrature::integrate` measures the parent piece again per split (`instructions`)
- `numerical_analysis` `kriging-fit`: `scattered::krige` fills both covariance triangles (`instructions`)
- `numerical_analysis` `kriging-predict`: `scattered::predict` solves each query column alone in place of one blocked solve (`cycles`)
- `numerical_analysis` `scattered-interpolate`: `scattered::query` builds `natural_neighbor()` per query in place of per worker (`instructions`)
- `optimization` `lp`: `linear::allocation` bounds shares by constraint rows in place of variable bounds (`instructions`)
- `optimization` `qp`: `conic::solve` builds a Clarabel solver per update in place of updating it (`instructions`)
- `optimization` `nsga2-rank`: `pareto::rank` finds fronts by linear scan in place of `partition_point` (`instructions`)
- `regression` `polynomial`: `estimate` takes a full SVD in place of `thin_svd` (`instructions`)
- `regression` `nonlinear-fit`: `minima` runs trust-region starts sequentially (`wall_ns`)
- `regression` `covariance`: `uncertainty` forces the gram product for HC3 and Newey-West (`instructions`)
- `signal_processing` `fft`: `transforms::spectrum` runs a complex FFT over zero imaginary parts (`instructions`)
- `signal_processing` `welch`: `power::frames` plans an FFT per frame in place of once per estimate (`instructions`)
- `signal_processing` `band-power`: `power::banded` sums with plain `+` in place of `algebraic_add`, losing vectorization (`cycles`)
- `signal_processing` `iir`: `filters::filter` runs each biquad as a full pass in place of folding the cascade per sample (`cycles`)
- `signal_processing` `convolution`: `convolution::convolve` uses direct convolution in place of `conv_fft_par` (`instructions`)
- `signal_processing` `decay`: `Decay::new` sums the backward integral per sample (`instructions`)
- `stats` `sketch`: `Summary::extend` merges a one-sample summary per value (`instructions`)
- `stats` `quantile`: `descriptive::quantile` expands weighted rows into copies (`instructions`)
- `stats` `dependence`: `descriptive::symmetric` computes both triangles (`instructions`)
- `stats` `saltelli`: `Saltelli::indices` recomputes pooled variance per dimension (`instructions`)
- `stats` `morris`: `Morris::effects` rebuilds the effect matrix per dimension (`instructions`)
- `stats` `bootstrap`: `inference::bootstrap` maps resamples sequentially (`wall_ns`)
- `stats` `calibration`: `calibration::calibrate` samples chains sequentially (`wall_ns`)
- `process` `line-split`: `lines` copies each complete line before calling the reader, bypassing `ByteSlice::lines_with_terminator` (`instructions`)
- `process` `spawn-reap`: `Group::reap` polls `try_wait` with a sleep in place of awaiting `wait` (`wall_ns`)
- `telemetry` `json-event`: `Located::format_event` clones the resource value per record (`instructions`)
- `telemetry` `otlp-batch`: `Providers::new` uses the simple exporter in place of the batch exporter (`instructions`)
- `telemetry` `request-span`: `Call::finish` builds its histogram per call (`instructions`)
- `console` `console-run`: `formats::written` flushes after every row in place of once per batch (`wall_ns`)
- `tui` `tui-keys`: `session::batched` redraws after every input in place of once per batch (`wall_ns`)
