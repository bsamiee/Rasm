# [TESTS]

## [01]-[DIAGNOSTICS]

Runner evidence comes before a debugger. Use `typescript:typescript-testing` for diagnostic configuration:
- `vitest run <file> --detectAsyncLeaks` names timers, sockets, and handles a file that hangs at exit left open
- Run `playwright trace` in a temporary directory. `trace open` writes `.playwright-cli/` under its working directory

```bash
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
playwright trace open <absolute-path-to-trace.zip>
playwright trace actions --errors-only
playwright trace action <number>
playwright trace errors
playwright trace close
```

Playwright traces hold actions, pages, console output, and network traffic, and local variables need an attach.

## [02]-[VITEST_ATTACH]

Node suites launch under js-debug, which follows forked workers:
1. Launch `session` on `<project>/node_modules/vitest/vitest.mjs` with `cwd`, `args: ["run", "<file>", "-t", "<name>"]`, and `children: true`
2. Read stops in the `forks.js` child, or under `--pool threads` in a worker thread of the entry process
3. Set breakpoints where a value is produced, as Vitest catches a failed assertion before `uncaught` sees it

Browser suites take an attach to their page:
1. Run `vitest run <test file> --inspect-brk=127.0.0.1:<port> --no-file-parallelism` in the background
2. Run `curl -s http://127.0.0.1:<port>/json/list` until it lists `Vitest Browser Runner`
3. Attach `session` with `language` `javascript`, `address` `127.0.0.1:<port>`, breakpoints, and `settings`:

```json
{ "type": "pwa-chrome", "webRoot": "<project>", "urlFilter": "*__vitest_test__*" }
```

4. Continue past `Paused on debugger statement`, and `detach` to let the suite exit

## [03]-[PLAYWRIGHT_ATTACH]

Playwright specs run in a worker process js-debug follows:
1. Launch `session` on `node_modules/@playwright/test/cli.js` with `cwd`, `args: ["test", "<spec>", "--workers=1", "--timeout=0"]`, `children: true`
2. Read stops in the `workerProcessEntry.js` child, where `--timeout=0` keeps a paused test running
3. Add `--remote-debugging-port=<port>` to `use.launchOptions.args` and attach `pwa-chrome` to it for page scripts
