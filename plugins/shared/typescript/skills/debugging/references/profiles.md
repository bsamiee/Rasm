# [PROFILES]

Diagnostic evidence Node writes to scratch directories without interactive stepping.

## [01]-[PROCESS_TIMEOUT]

Triage hanging Node processes by aborting after a bounded duration and capturing active handles, worker stacks, and diagnostic reports. Use `typescript:node` for CLI flag and `--config-file` syntax:

```bash
node --process-timeout=30s --process-timeout-worker-stacks --report-on-process-timeout --report-dir=<dir> <entry>
```

- `--process-timeout=<duration>` requires an explicit unit (`ms`, `s`, `m`, or `h`; unitless values exit `9`) and aborts with exit `124`
- `--process-timeout-worker-stacks` appends JavaScript stacks for live `worker_threads`; `--report-on-process-timeout` writes a full JSON report

## [02]-[CRASH_REPORTS]

```bash
node --report-uncaught-exception --report-on-fatalerror --report-dir=<dir> --report-filename=report.json <entry>
jq '{event: .header.event, message: .javascriptStack.message, stack: .javascriptStack.stack, handles: (.libuv | length)}' <dir>/report.json
```

- Pass `--report-on-signal` to trigger an on-demand report via `SIGUSR2`
- Reports record stacks, heap statistics, and libuv handles without local variables; inspect native crashes through `tool:debugging`

## [03]-[CPU_AND_HEAP]

Capture CPU hotspots in a scratch folder and rank top functions by self time in milliseconds:

```bash
node --cpu-prof --cpu-prof-dir=<dir> --cpu-prof-name=cpu.cpuprofile <entry>
jq -r '.nodes as $n | ([.samples, .timeDeltas] | transpose | group_by(.[0]) | map({id: .[0][0], us: (map(.[1]) | add)})) as $t
    | ($n | map({key: (.id | tostring), value: "\(.callFrame.functionName) \(.callFrame.url | split("/") | last):\(.callFrame.lineNumber + 1)"}) | from_entries) as $f
    | $t | map({f: $f[.id | tostring], us}) | group_by(.f) | map({f: .[0].f, ms: ((map(.us) | add) / 1000 | round)}) | sort_by(-.ms) | .[:10][] | "\(.ms)\t\(.f)"' <dir>/cpu.cpuprofile
```

Diagnose allocation spikes and retained memory leaks:
1. Run `node --heap-prof --heap-prof-dir=<dir> <entry>` for whole-run allocation sampling
2. Write live snapshots at debugger stops via `process.getBuiltinModule('node:v8').writeHeapSnapshot('<dir>/<name>.heapsnapshot')`
3. Run `chrome-devtools compare_heapsnapshots <before> <after>` to rank retained classes by growth between repeated iterations
4. List new object ids via `compare_heapsnapshots --classIndex <index>` and trace retainers with `get_heapsnapshot_retaining_paths` (`--maxDepth 6`)
5. Stop the scratch daemon via `chrome-devtools stop` using the same `--sessionId`

## [04]-[HANDLES]

Identify handles preventing process exit:
1. Evaluate `process.getActiveResourcesInfo().join()` at a pause to list active resource types
2. Inspect `process.report.getReport().libuv` for handle `type`, `is_active`, and addresses
3. Run `vitest run <file> --detectAsyncLeaks` to pinpoint leaked async resources per test file
