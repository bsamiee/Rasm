# [COMPILER]

Profiling and tracing slow type checking, project builds, or module resolution in the native Go `tsc` compiler.

## [01]-[TIMING_AND_TRACE]

Measure phase durations, type instantiations, and module resolution paths before changing types or configs:

```bash
tsc --noEmit --extendedDiagnostics
tsc --noEmit --generateTrace <dir>
tsc --noEmit --traceResolution
```

- `--extendedDiagnostics` reports file counts, phase times, memory, and `Instantiations` (a deterministic regression metric)
- `--generateTrace <dir>` writes `trace.json`, `types_<n>.json`, and `legend.json` pinpointing slow files, union checks, and recursive types
- `--traceResolution` prints `package.json` `exports`, condition matching, and fallback steps when imports fail or misresolve
- Pass `--stopBuildOnErrors` under `tsc --build` to halt on the first failing project reference

## [02]-[PPROF]

Capture native Go CPU and memory profiles from `tsc` directly into a scratch directory without rebuilding the compiler:

```bash
tsc --noEmit --checkers 1 --pprofDir <dir>
go tool pprof -top <dir>/*-cpuprofile.pb.gz
go tool pprof -alloc_space -top <dir>/*-memprofile.pb.gz
```

- `--pprofDir <dir>` writes `<pid>-cpuprofile.pb.gz` and `<pid>-memprofile.pb.gz` profiles inspectable with `go tool pprof`
- Pass `--checkers 1` when profiling to serialize checker goroutines and remove cache contention (default is 4; `--builders <n>` tunes `--build`)
- Inspect hot spots in `relater.go` when wide intersections or unannotated generic variance cause repeated structural expansion
