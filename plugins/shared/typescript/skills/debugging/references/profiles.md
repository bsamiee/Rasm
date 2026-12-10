# [PROFILES]

Node writes each kind of evidence to a scratch folder by itself.

## [01]-[PROCESS_TIMEOUT]

Hanging processes abort at a deadline and print what keeps them alive. Use `typescript:node` for flag and configuration file syntax:

```bash
node --process-timeout=30s --process-timeout-worker-stacks --report-on-process-timeout --report-dir=<dir> <entry>
```

- `--process-timeout` takes a unit (`ms`, `s`, `m`, `h`) and aborts with exit `124`
- `--process-timeout-worker-stacks` adds stacks of live `worker_threads`, and `--report-on-process-timeout` a JSON report

## [02]-[CRASH_REPORTS]

Reports hold stacks, heap statistics, and libuv handles at a crash:

```bash
node --report-uncaught-exception --report-on-fatalerror --report-dir=<dir> --report-filename=report.json <entry>
jq '{event: .header.event, message: .javascriptStack.message, stack: .javascriptStack.stack, handles: (.libuv | length)}' <dir>/report.json
```

- `--report-on-signal` writes a report of a running process on `SIGUSR2`
- Use `tool:debugging` for native crashes

## [03]-[CPU_AND_HEAP]

CPU profiles rank functions by self time in milliseconds:

```bash
node --cpu-prof --cpu-prof-dir=<dir> --cpu-prof-name=cpu.cpuprofile <entry>
jq -r '.nodes as $n | ([.samples, .timeDeltas] | transpose | group_by(.[0]) | map({id: .[0][0], us: (map(.[1]) | add)})) as $t
    | ($n | map({key: (.id | tostring), value: "\(.callFrame.functionName) \(.callFrame.url | split("/") | last):\(.callFrame.lineNumber + 1)"}) | from_entries) as $f
    | $t | map({f: $f[.id | tostring], us}) | group_by(.f) | map({f: .[0].f, ms: ((map(.us) | add) / 1000 | round)}) | sort_by(-.ms) | .[:10][] | "\(.ms)\t\(.f)"' <dir>/cpu.cpuprofile
```

Growing memory narrows from allocation to retainer:
1. Run `node --heap-prof --heap-prof-dir=<dir> <entry>` to sample allocations of a whole run
2. Evaluate `process.getBuiltinModule('node:v8').writeHeapSnapshot('<dir>/<name>.heapsnapshot')` at a stop before and after one iteration
3. Run `chrome-devtools compare_heapsnapshots <before> <after>` to rank classes by growth
4. List new object ids with `--classIndex <index>`, and trace one with `get_heapsnapshot_retaining_paths`
5. Run `chrome-devtools stop` with the same `--sessionId`

## [04]-[HANDLES]

Processes that stay alive name their handles at a pause:
- `process.getActiveResourcesInfo()` lists active resource types
- `process.report.getReport().libuv` lists each handle's `type`, `is_active`, and address
