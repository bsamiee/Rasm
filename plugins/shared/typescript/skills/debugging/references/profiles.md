# [PROFILES]

Evidence Node writes to files, each run in a scratch folder.

## [01]-[CRASH]

```bash
node --report-uncaught-exception --report-on-fatalerror --report-dir=<dir> --report-filename=report.json <entry>
jq '{event: .header.event, message: .javascriptStack.message, stack: .javascriptStack.stack, handles: (.libuv | length)}' <dir>/report.json
```

- `--report-on-signal` writes one on `SIGUSR2`
- Reports hold stacks, heap sizes, and handles and no variable, so a value question takes a launch
- Native crashes leave an `.ips` report, which `tool:debugging` reads

## [02]-[CPU]

```bash
node --cpu-prof --cpu-prof-dir=<dir> --cpu-prof-name=cpu.cpuprofile <entry>
jq -r '.nodes as $n | ([.samples, .timeDeltas] | transpose | group_by(.[0]) | map({id: .[0][0], us: (map(.[1]) | add)})) as $t
    | ($n | map({key: (.id | tostring), value: "\(.callFrame.functionName) \(.callFrame.url | split("/") | last):\(.callFrame.lineNumber + 1)"}) | from_entries) as $f
    | $t | map({f: $f[.id | tostring], us}) | group_by(.f) | map({f: .[0].f, ms: ((map(.us) | add) / 1000 | round)}) | sort_by(-.ms) | .[:10][] | "\(.ms)\t\(.f)"' <dir>/cpu.cpuprofile
```

Each line prints self time in milliseconds and the function with its line.

## [03]-[HEAP]

1. `node --heap-prof --heap-prof-dir=<dir> <entry>` writes the allocations of a whole run
2. Evaluate `process.getBuiltinModule('node:v8').writeHeapSnapshot('<dir>/<name>.heapsnapshot')` at a stop to write a snapshot of live objects
3. `chrome-devtools compare_heapsnapshots <before> <after>` ranks classes by growth between snapshots taken before and after a repeated action
4. `chrome-devtools compare_heapsnapshots <before> <after> --classIndex <index>` lists the grown class's new objects by `@<id>`
5. Find retaining paths with `chrome-devtools get_heapsnapshot_retaining_paths <after> <id> --maxDepth 6`
   - Output reports depth truncation -> increase `--maxDepth`
6. `chrome-devtools stop` ends the daemon. Use the same `--sessionId` on each call to use a scratch daemon

## [04]-[HANDLES]

Processes that never exit name what holds them:
1. `evaluate` `{"expression": "process.getActiveResourcesInfo().join()"}` lists live resource types
2. `process.report.getReport().libuv` lists each handle with `type`, `is_active`, and address
3. `vitest run <file> --detectAsyncLeaks` reports async resources each test file leaves open
