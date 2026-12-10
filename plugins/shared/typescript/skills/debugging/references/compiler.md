# [COMPILER]

Native `tsc` measures slow checks, slow builds, and wrong module resolution itself.

## [01]-[TIMING_AND_TRACE]

Each flag answers one question:

```bash
tsc --noEmit --extendedDiagnostics
tsc --noEmit --generateTrace <dir>
tsc --noEmit --traceResolution
```

- `--extendedDiagnostics` prints phase times, memory, and `Instantiations`, which repeats exactly and compares a type before and after an edit
- `--generateTrace` writes `trace.json`, `types_<n>.json`, and `legend.json`, naming slow files, unions, and recursive types
- `--traceResolution` prints `exports` conditions and fallbacks tried for each import

## [02]-[PPROF]

Compiler CPU and allocation profiles open in Go `pprof`:

```bash
tsc --noEmit --checkers 1 --pprofDir <dir>
go tool pprof -top <dir>/*-cpuprofile.pb.gz
go tool pprof -alloc_space -top <dir>/*-memprofile.pb.gz
```

- `--checkers 1` runs one checker, so a profile holds no contention between checkers
- Time in `relater.go` is structural comparison, from wide intersections or generics without `in` and `out` annotations
