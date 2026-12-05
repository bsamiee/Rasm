# [TESTS]

Test runners under a launch run tests in worker processes, which `children: true` follows.

## [01]-[VITEST]

Node projects stop in Vitest's test worker:
1. `session` launch with `program` `<project>/node_modules/vitest/vitest.mjs` and `cwd` `<project>`:
   - `args`: `["run", "<test file>", "-t", "<test name>"]`
   - `children: true`, with `breakpoints` in the test or the code it reaches
2. Answer stops in program 2 (`forks.js`)

- Pool `forks`, the default, runs test files in child processes, and `--pool threads` runs them in worker threads, followed without `children`
- More than one test file takes `--no-file-parallelism`, so one file runs at a time
- Assertions throw inside Vitest's runner, which catches them, so `uncaught` stops on none and a breakpoint goes on the line that produces the value

## [02]-[VITEST_BROWSER]

Browser mode runs tests in a Chromium page. The inspector flag opens the browser's port and stops the test at its first statement:
1. Run `vitest run <test file> --inspect-brk=127.0.0.1:<port> --no-file-parallelism` in the background
2. `curl -s http://127.0.0.1:<port>/json/list` lists page `Vitest Browser Runner`
3. `session` attach with `language` `javascript`, `address` `127.0.0.1:<port>`, test breakpoints, and the `settings` object below

    ```json
    {"type": "pwa-chrome", "webRoot": "<project>", "urlFilter": "*__vitest_test__*"}
    ```

4. When the answer says `Paused on debugger statement`, `resume` `continue` runs to the next breakpoint
5. `session` `detach` lets the suite run to its end

## [03]-[PLAYWRIGHT]

Specs stop in Playwright's worker process:
1. `session` launch with `program` `<project>/node_modules/@playwright/test/cli.js` and `cwd` `<project>`:
   - `args`: `["test", "<spec>", "--workers=1", "--timeout=0"]`
   - `children: true`, with `breakpoints` in the spec or fixture
2. Answer stops in program 2 (`workerProcessEntry.js`)

- `--timeout=0` keeps a paused test from timing out
- `use.launchOptions.args` holding `--remote-debugging-port=<port>` opens the browser's port beside Playwright's own connection
- Pages a spec drives attach through that port by `browsers.md` `[02]` while the spec runs

## [04]-[TRACES]

Traces of a failed run are read first, from a scratch folder, as `trace open` writes `.playwright-cli/` into the working folder:

```bash
playwright trace open <trace.zip>
playwright trace actions --errors-only
playwright trace action <number>
playwright trace errors
playwright trace close
```

Traces hold actions, pages, console, and network, and no variable of the spec or the page.
