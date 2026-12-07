# [TESTS]

## [01]-[DIAGNOSTICS]

Collect runner diagnostics before attaching a live debugger:
- Run `vitest run <file> --detectAsyncLeaks` to flag timers, sockets, or handles left open after Node test files complete
- Enable `experimental.traceTimeline: true` in Vitest Node runs to print retry timelines for `expect.poll`, `vi.waitFor`, and `vi.waitUntil`
- Configure Vitest browser mode with `browser.traceView` (`failure-only`, `ariaSnapshot: true`) and `browser.locators.errorFormat: 'aria'`
- Run `playwright trace open` inside a scratch directory (`trace open` writes `.playwright-cli/` into the working directory):

```bash
playwright trace open <trace.zip>
playwright trace actions --errors-only
playwright trace action <number>
playwright trace errors
playwright trace close
```

Playwright traces record actions, pages, console output, and network traffic without local spec variables.

## [02]-[VITEST_ATTACH]

Launch Vitest Node suites under js-debug with `children: true` to follow forked test workers:
1. Launch `session` on `<project>/node_modules/vitest/vitest.mjs` with `cwd`, `args: ["run", "<file>", "-t", "<name>"]`, and `children: true`
2. Inspect stops inside `forks.js` (`--pool threads` uses worker threads without `children`; pass `--no-file-parallelism` for multi-file runs)
3. Place breakpoints where values are produced; Vitest catches thrown assertion errors, preventing `uncaught` exception breaks

Attach Vitest browser mode pages over Chrome DevTools Protocol:
1. Run `vitest run <test file> --inspect-brk=127.0.0.1:<port> --no-file-parallelism` in the background
2. Query `curl -s http://127.0.0.1:<port>/json/list` to locate `Vitest Browser Runner`
3. Attach `session` with `language` `javascript`, `address` `127.0.0.1:<port>`, breakpoints, and `settings`:

```json
{"type": "pwa-chrome", "webRoot": "<project>", "urlFilter": "*__vitest_test__*"}
```

4. Continue past the initial `Paused on debugger statement` stop and `detach` when finished to let the suite exit

## [03]-[PLAYWRIGHT_ATTACH]

Launch Playwright specs under js-debug to pause inside the test worker:
1. Launch `session` on `node_modules/@playwright/test/cli.js` with `cwd`, `args: ["test", "<spec>", "--workers=1", "--timeout=0"]`, `children: true`
2. Inspect stops in the `workerProcessEntry.js` child (`--timeout=0` prevents test timeouts while paused)
3. Add `--remote-debugging-port=<port>` to `use.launchOptions.args` and attach `pwa-chrome` to `127.0.0.1:<port>` to debug page scripts simultaneously
