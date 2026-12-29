# [RUST_BENCHMARK_SUITES]

[Rust benchmarks](../../support/rust/bench/) use the same cases for every measurement profile.

[Rust benchmark design](../../../docs/benchmarks/rust.md) · [Comparison options and metric names](../../../docs/benchmarks/gate.md)

## [01]-[PROFILES]

| [INDEX] | [PROFILE]      | [RUNNER]                        | [METRICS]                                      |
| :-----: | :------------- | :------------------------------ | :--------------------------------------------- |
|  [01]   | `timing`       | Criterion                       | `wall_ns`                                      |
|  [02]   | `counters`     | Kernel counters                 | `instructions`, `cycles` and platform counters |
|  [03]   | `instructions` | Gungraun and Callgrind on Linux | `instructions` from Callgrind `Ir`             |

- Platform counters include `p_cycles`, `p_core_ratio` and `energy_nj` on macOS and `cache_misses` and `branch_misses` on Linux
- Nx compares local merge-base and working-tree executables using Criterion's sample JSON
- The instructions profile reads Gungraun's Callgrind summary JSON from the current run

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/rust/<suite>/
│   ├── Cargo.toml
│   ├── <profile>.rs
│   ├── workloads/lib.rs
│   ├── workloads/<area>.rs
│   └── fixtures/
└── support/rust/bench/
```

- Each `rasm-bench-<suite>` declares one `[[bench]]` with `harness = false` per profile. Unrecognized names select `timing`
- The three profiles call the suite library’s `cases()`. Group workloads by capability under `workloads/`. Observability keeps its single workload module in `workloads.rs`
- AI and terminal compile `workloads.rs` in each benchmark target. Their fixtures use the executable paths and temporary directory Cargo supplies to that target
- Mathematics covers dependencies, layouts and networks. Terminal covers console, interactive and process cases
- Product cases use Cargo artifact dependencies. Set `package.metadata.nx.host` in the [suite manifest](ai/Cargo.toml) to the owning host
- Give each case a unique `<operation>/<regime>/<size>` ID in lowercase, such as `mesh-boolean/coplanar/49152-triangles`
- Join words with hyphens. Drivers reject duplicate IDs

## [03]-[CASES]

`Case` constructors take input points, a label, and functions for fixture preparation, the operation and its output check. Choose the constructor that matches how the operation owns state. [Harness case constructors](../../support/rust/bench/case.rs)

| [INDEX] | [CONSTRUCTOR]                   | [MEASURED_CALL]                                                                              |
| :-----: | :------------------------------ | :------------------------------------------------------------------------------------------- |
|  [01]   | `new`                           | Borrows a shared input                                                                       |
|  [02]   | `mutating`                      | Mutates a fresh clone                                                                        |
|  [03]   | `stateful`                      | Mutates state retained across calls                                                          |
|  [04]   | `per_call`                      | Takes ownership of fresh setup state and hands the output to the check by value              |
|  [05]   | `warm_per_call`                 | Combines retained state with fresh per-call setup                                            |
|  [06]   | `awaited`, `awaited_per_call`   | Runs a future on a runtime, with fresh call setup in the latter                              |

- Setup records an expected digest. After measurement the harness compares the result digest or reports `Refused`
- `pooled` marks parallel cases. The macOS performance-core ratio remains visible, with the 98% floor applied to single-threaded cases
- Seed generated inputs with `ChaCha8Rng`. `StdRng` can change its stream across Rand releases
- Allocation counts promised by a path belong in an `allocation` target under `tests/libs/rust`, using `rasm_testing::CountingAlloc`

## [04]-[RUNS]

- `@rasm/nx-rust` infers the `bench` target and profiles. Use `-c <profile>` to select one
- Default runs alternate the working tree and merge base for timing, plus macOS counters or Linux Callgrind instructions
- Each target writes `<outputPath>/<project>-<target>.bench.json`
- Merge-base benchmarks share the workspace's Cargo build directory, allowing reuse of compatible registry artifacts
- `instructions` requires Linux and Valgrind. Nx caches each tree’s locked `gungraun-runner` by runner version and toolchain
- Linux `counters` requires an accessible hardware PMU and `kernel.perf_event_paranoid` at 2 or below for unprivileged measurements
- Counters and Callgrind omit subprocess work. Choose `wall_ns` for `derang` and `muxer`

[Nx Rust executor](../../../products/developer/nx/rust/executors/bench/executor.ts)

## [05]-[SUITES]

Each entry names the production change the case catches and the metric that first shows the regression.

### [05.1]-[AI](ai/workloads.rs)

- `derang` `breakpoint-edit` skips the `rasm_mcp::report::Report` budget and sends one row per held breakpoint (`wall_ns`)
- `mcp` `hub-request`: `Instrumentation::finish` builds the operation `Histogram` per request in place of its `LazyLock` (`instructions`)
- `mcp` `report-layout` detects `Cell::render` formatting the same rows again on each budget pass (`instructions`)
- `mcp` `tool-arguments`: `ToolRoute` closure compiles `jsonschema::validator_for` per call in place of once per declaration (`instructions`)
- `mcp_muxer` `muxer-relay` detects `Generation::register` waiting for `Activity::callers` to empty, serializing calls per upstream (`wall_ns`)
- `http` `serve`: `serve` wraps every exact-size body in a stream, dropping the `size_hint` guard (`wall_ns`)

### [05.2]-[Data](data/workloads/lib.rs)

- `arrow` `parquet-write`: `storage::write` pushes rows into the `ArrayBuilder` one record at a time in place of `extend` per chunk (`instructions`)
- `arrow` `parquet-scan`: `conformed` casts every column of every batch, dropping the same-type shortcut (`instructions`)
- `arrow` `parquet-lookup`: `storage::lookup` stops pruning pages by page-index bounds and decodes each page of a kept row group (`instructions`)
- `arrow` `batch-decode`: `conformed` copies every `LargeList` through `take()`, dropping the `whole()` check (`instructions`)

### [05.3]-[Documents](documents/workloads/lib.rs)

- `pdf` `pdf-author` detects when `content::glyphs` rebuilds the same font for every `GlyphRun` (`instructions`)
- `pdf` `pdf-render` detects when `Painter::draw` creates a fresh `RenderCache` for each page (`instructions`)
- `pdf` `pdf-paths` detects when `Clip::limit` computes a Boolean intersection for rectangles wholly inside the clip (`instructions`)
- `pdf` `pdf-text` detects when `extraction::page_results` calls `Document::engine` for each page (`instructions`)
- `pdf` `pdf-edit assemble` detects when `placement::append` copies the shared Courier font for each selected page (`instructions`)
- `pdf` `pdf-edit overlay` detects when `overlay::tinted` calls `Document::embedded` on both sources for each sheet (`instructions`)
- `pdf` `pdf-edit set-fields` detects when `metadata::set_fields` appends a separate incremental update for each page (`instructions`)
- `typst` `typst-compile` detects when `World::source` reparses unchanged files after an edit to the last section (`instructions`)
- `typst` `typst-records` detects rebuilding the Typst library per record in parallel batches. Only `cold` clears the compiler cache (`instructions`)
- `typst` `typst-export` detects duplicate rendering if `Entry::fingerprint` encodes PDF, PNG or SVG output before publication (`wall_ns`)
- `typst` `typst-diagrams/mermaid` detects when `Compiler::compile` renders each distinct flowchart twice to collect SVG evidence (`instructions`)
- `workbooks` `workbook-records` detects `reading::records` copying cells before decoding each typed row (`instructions`)
- `workbooks` `workbook-recalculate` detects `xlsx::evaluation::recalculate` importing the formula model twice for a single worksheet (`instructions`)
- `workbooks` `workbook-write` detects a second conversion pass over a staged block in `xlsx::block` (`instructions`)
- `workbooks` `workbook-fill` detects inserting rows one at a time in `xlsx::editing::replace` (`instructions`)
- `workbooks` `workbook-edit/fixed-fanout` detects `Schema::calculate` updating unrelated accounts after one edit in a group of 16 (`instructions`)
- `workbooks` `workbook-edit/all-related` detects `State::related_rows` sorting all entries before summing them for one account (`instructions`)
- `workbooks` `workbook-edit/wide` detects `Pending::normalize` rescanning unchanged fields when an entry moves between accounts (`instructions`)

### [05.4]-[Geometry](geometry/workloads/lib.rs)

- `form_finding` `relaxation`: `relaxation::equilibrium` drops the kinetic damping reset (`instructions`)
- `form_finding` `force-density` detects `densities::equilibrium` rebuilding the network's symbolic LU per call (`instructions`)
- `form_finding` `inverse-form` detects `inverse::optima` computing finite differences for a gradient available from the adjoint (`instructions`)
- `implicit_modeling` `sdf-sample`: `evaluate` builds a `ShapeBulkEval` per chunk (`map` in place of `map_init`) (`instructions`)
- `implicit_modeling` `dual-contour`: interval pass in `meshing::mesh` subdivides straddling cells to leaf depth (`instructions`)
- `implicit_modeling` `interval-bounds`: `bounds` evaluates straddling cells already inside the enclosure (`instructions`)
- `implicit_modeling` `surface-project`: `project` samples every point per Newton step, not only active ones (`instructions`)
- `mesh` `mesh-boolean`: `Solid::checked` runs the nesting check on every boolean result (`instructions`)
- `mesh` `mesh-import`: `Solid::new` sends unrepaired imports through the robust rebuild path (`instructions`)
- `mesh` `minkowski` detects `csg::minkowski` running `rebuild_with_rule` even on results free of self-intersections (`instructions`)
- `mesh` `mesh-reduce`: pinched edge pass in `reduction::reduce` scans or sorts per edge (`instructions`)
- `mesh` `mesh-refine`: `refinement::refine` smooths the divided mesh in place of the coarse one (`instructions`)
- `mesh` `mesh-section`: `sections::contours` transforms the solid into plane space per contour (`instructions`)
- `mesh` `curvature`: `measures::curvature` rebuilds the merge or degree map per vertex (`instructions`)
- `mesh` `shell-decompose`: `decompose` rebuilds the `WindingIndex` per void probe, dropping its cache and box prefilter (`instructions`)
- `planar_geometry` `polyline-boolean`: `checked` scans all segment pairs in place of the spatial index (`instructions`)
- `planar_geometry` `region-offset` detects `offsets::offset_region` dropping `aabb_index` or turning on self-intersection handling (`instructions`)
- `planar_geometry` `segment-intersections`: `paths::along` sums segment lengths per station in place of `Polyline::lengths` (`instructions`)
- `planar_geometry` `cdt`: `Triangulation::new` inserts vertices and constraints one at a time in place of `try_bulk_load_cdt` (`instructions`)
- `planar_geometry` `voronoi` detects `Voronoi::clip` clipping every cell against bodies outside the index hits (`instructions`)
- `proximity` `bvh-refit`: `Assembly::place` rebuilds the tree in place of partial update, refit, and incremental optimization (`instructions`)
- `proximity` `ray-hits` tests every leaf when `RayQuery::first` stops pruning nodes by the nearest hit in `rays::query` (`instructions`)
- `proximity` `ray-occluded` visits more leaves when `RayQuery::occluded` skips the node bounds test in `rays::query` (`instructions`)
- `proximity` `clash` computes each pair twice when `contacts::clashes` filters pair order after `query::contact` (`instructions`)
- `proximity` `point-project` visits more nodes when `projections::project` drops the box distance lower bound (`instructions`)
- `proximity` `point-contain` ignores the tolerance in the leaf test of `projections::containing` (`instructions`)
- `proximity` `kd-build`: `Cloud::new` builds the kd-tree on one thread (`wall_ns`)
- `proximity` `point-cloud` runs `Cloud::normals` on one thread (`wall_ns`)
- `proximity` `icp`: plane `register` reruns neighbor search and normals per pair each iteration, skipping its cache (`instructions`)

### [05.5]-[Geospatial](geospatial/workloads/lib.rs)

- `site` `scale-factors` detects `Projection::factors` rebuilding its PROJ objects and ellipsoid metadata per grid point (`instructions`)
- `site` `survey` detects `Boundary::courses` constructing `Geodesic::wgs84()` for every edge (`instructions`)
- `solar` `incidence`: `Occlusion::incidence` allocates its array row-major, striding each column write (`cycles`)
- `solar` `sky-view` traverses `RayQuery::crossings` for opaque scenes when `Occlusion::expose` could stop at the first obstruction with `RayQuery::occluded` (`instructions`)
- `solar` `solar-envelope`: `envelope` bulk-loads the edge `RTree` per cell in place of once per heading (`instructions`)
- `solar` `sunlit-sampling` detects `events::samples` scanning lit windows from the start on each lookup (`instructions`)
- `weather` `sky-matrix`: `sky::matrix` allocates radiance row-major, striding each hour column (`cycles`)
- `weather` `irradiance` spends more time in `Occlusion::expose` if back-facing rays get full reach (`instructions`)
- `weather` `epw-read`: `epw::read` dates each row through a time zone lookup in place of the fixed offset (`instructions`)
- `weather` `epw-write`: `epw::write` checks steps and dates rows through the time zone (`instructions`)
- `weather` `typical-year`: `Hours::typical` ranks daily means by linear count in place of `partition_point` (`instructions`)
- `weather` `grib-sample` rebuilds the `SamplingGrid` for each message when `Sampler::sample` skips its cache (`instructions`)

### [05.6]-[Graphics](graphics/workloads/lib.rs)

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

### [05.7]-[Interchange](interchange/workloads/lib.rs)

- `bcf` `bcf-read`: `read` scans archive names linearly in place of the keyed map (`instructions`)
- `bcf` `bcf-write`: `write` checks duplicate entries by scanning written pairs (`instructions`)
- `bcf` `bcf-merge`: `merge` replaces held topics with `shift_remove_full` (`instructions`)
- `dwg` `dwg-linework` detects `Projection::layers` creating one layer per entity when it can merge runs (`instructions`)
- `dwg` `dwg-layouts` detects `layouts::project_pages` deep-copying model entities per viewport when `get_entity_arc` can share them (`instructions`)
- `dwg` `dwg-drawing` detects `Authoring::author_layers` cloning and replacing the DXF layer per element (`instructions`)
- `ifc` `ifcx-read`: `Path::from_str` allocates a `String` and `Arc<str>` per segment (`instructions`)
- `ifc` `ifcx-compose`: `compose_partial` holds a second `Arc` to the root, so `make_mut` copies the path per node (`instructions`)
- `ifc` `ifcx-relations`: `spatial::relations` decodes each child class again in place of the classified map (`instructions`)
- `ifc` `ifcx-diff`: `edits::diff` clones every restated value before comparing (`instructions`)
- `ifc` `ifcx-merge`: `edits::merge` finds nodes by linear scan in place of the flattened maps (`instructions`)
- `ifc` `ifcx-instances` detects `schemas::decode` decoding meshes through a `serde_json::to_value` round trip (`instructions`)
- `ifc` `alignment-project`: `Alignment::samples` steps at the chord sagitta, multiplying `frame()` calls (`instructions`)

### [05.8]-[Mathematics](mathematics/workloads/lib.rs)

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
- `networks` `catchment` detects `Search::run` scanning every settled label when only arrivals at the current node can dominate it (`instructions`)
- `networks` `route`: `route` scans every edge per hop in place of `graph.edges(from)` (`instructions`)
- `networks` `max-flow`: `flows::Capacity` arithmetic validates each residual update (`instructions`)
- `dynamic_simulation` `ode`: `assign` rebuilds the sparse Jacobian from triplets per evaluation (`instructions`)
- `dynamic_simulation` `ode-gradient`: `Free::sens_mul_inplace` balancing twice, or the adjoint assembling stiffness per call (`instructions`)
- `dynamic_simulation` `ode-sweep`: `ode::sweep` solves parameter columns sequentially (`wall_ns`)
- `dynamic_simulation` `steady-state` detects `Network::steady` replacing sparse Cholesky factorization with dense LU (`instructions`)
- `dynamic_simulation` `cosimulation`: `master::trajectory` rebuilds coupling lists per communication step (`instructions`)
- `dynamic_simulation` `master`: `cosimulation::grouped` makes one FMI call per value reference in place of per type (`instructions`)
- `dynamic_simulation` `rhs` detects `Network::conduct` materializing the transposed incidence matrix per call (`instructions`)
- `numerical_analysis` `spline-fit` detects `Spline::grid` recomputing widths and secants per slope window (`instructions`)
- `numerical_analysis` `spline-evaluate` detects `Spline::evaluate` replacing `partition_point` with a linear scan (`instructions`)
- `numerical_analysis` `roots`: `roots::bracketed` hands `Toms748Root` a ULP tolerance in place of the caller's (`instructions`)
- `numerical_analysis` `quadrature`: `quadrature::integrate` measures the parent piece again per split (`instructions`)
- `numerical_analysis` `kriging-fit` detects `Kriging::fit` filling both covariance triangles (`instructions`)
- `numerical_analysis` `kriging-predict` detects `Kriging::predict` splitting a blocked solve into one solve per query column (`cycles`)
- `numerical_analysis` `scattered-interpolate`: `scattered::query` builds `natural_neighbor()` per query in place of per worker (`instructions`)
- `optimization` `lp`: `linear::allocation` bounds shares by constraint rows in place of variable bounds (`instructions`)
- `optimization` `qp`: `conic::solve` builds a Clarabel solver per update in place of updating it (`instructions`)
- `optimization` `nsga2-rank`: `pareto::rank` finds fronts by linear scan in place of `partition_point` (`instructions`)
- `regression` `polynomial`: `estimate` takes a full SVD in place of `thin_svd` (`instructions`)
- `regression` `nonlinear-fit`: `minima` runs trust-region starts sequentially (`wall_ns`)
- `regression` `covariance`: `uncertainty` forces the gram product for HC3 and Newey-West (`instructions`)
- `signal_processing` `fft`: `transforms::spectrum` runs a complex FFT over zero imaginary parts (`instructions`)
- `signal_processing` `welch` detects `WelchPlan::frames` replanning the FFT for every frame (`instructions`)
- `signal_processing` `band-power` detects `Spectrum::banded` losing vectorization when plain `+` replaces `algebraic_add` (`cycles`)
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

### [05.9]-[Observability](observability/workloads.rs)

- `telemetry` `json-event` detects `Located::on_event` cloning the resource value per record (`instructions`)
- `telemetry` `otlp-batch`: `Providers::new` uses the simple exporter in place of the batch exporter (`instructions`)
- `telemetry` `request-span`: `Call::finish` builds its histogram per call (`instructions`)

### [05.10]-[Terminal](terminal/workloads.rs)

- `process` `line-split`: `lines` copies each complete line before calling the reader, bypassing `ByteSlice::lines_with_terminator` (`instructions`)
- `process` `spawn-reap`: `Group::reap` polls `try_wait` with a sleep in place of awaiting `wait` (`wall_ns`)
- `console` `console-run` detects `Output::rows` flushing each row individually within a batch (`wall_ns`)
- `tui` `tui-keys` detects `Session::batch` redrawing after each input within a batch (`wall_ns`)
