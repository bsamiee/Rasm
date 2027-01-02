# [NODE_FLAGS_AND_RUNTIME]

Flags that bound, configure, and gate one Node process.

## [01]-[TIMEOUT_AND_REPORTS]

Timeouts and reports leave evidence of a hang or crash:

| [INDEX] | [FLAG]                            | [EFFECT]                                                             |
| :-----: | :-------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `--process-timeout=<duration>`    | Prints active handles after duration (`30s`, `60000ms`), exits `124` |
|  [02]   | `--process-timeout-worker-stacks` | Prints worker thread stacks when `--process-timeout` expires         |
|  [03]   | `--report-on-process-timeout`     | Writes diagnostic JSON report when `--process-timeout` expires       |
|  [04]   | `--report-on-fatalerror`          | Writes diagnostic report on V8 OOM or native fatal errors            |
|  [05]   | `--report-dir=<dir>`              | Sets the folder of every report                                      |

- `--process-timeout` takes a unit (`ms`, `s`, `m`, `h`), and exits `9` without one
- Use `typescript:typescript-debugging` for reading the evidence

## [02]-[CONFIG_AND_GATES]

Configuration files hold runtime flags, and gates open a module or access:

| [INDEX] | [FLAG]                                 | [EFFECT]                                                                 |
| :-----: | :------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | `--config-file[=<path>]`               | Loads flags from JSON, `node.config.json` of the cwd without a path      |
|  [02]   | `--no-strip-types`                     | Disables built-in `amaro` TypeScript execution for JS-only runs          |
|  [03]   | `--experimental-strip-private-modules` | Strips `.ts` of `private: true` packages installed under `node_modules`  |
|  [04]   | `--experimental-import-meta-resolve`   | Enables the parent URL argument of `import.meta.resolve(specifier, url)` |
|  [05]   | `--no-experimental-import-text`        | Disables `with { type: 'text' }` imports, on by default with a warning   |
|  [06]   | `--experimental-web-worker`            | Enables a global `Worker` as browsers have it, over `worker_threads`     |
|  [07]   | `--permission`                         | Enables permission model; requires explicit `--allow-*` grants           |
|  [08]   | `--allow-fs-vfs`                       | Grants `node:vfs` mount access under `--permission`                      |
|  [09]   | `--vfs-load=<spec>`                    | Pre-mounts a virtual filesystem provider before user code runs           |

- `--config-file` is stable (renamed from `--experimental-config-file`), and `--config-file path` with a space is refused
- Workspace packages link by pnpm symlink, so Node strips their real paths outside `node_modules` without the private-module flag
- Command line flags and `NODE_OPTIONS` override the config file

`--config-file` reads `nodeOptions`, each key a flag without its dashes, beside `test`, `watch`, and `permission` namespaces that turn on their subsystem:

```json
{
    "configs": [
        {
            "nodeVersion": 27,
            "config": {
                "nodeOptions": { "enable-source-maps": true, "report-on-fatalerror": true },
                "test": { "test-isolation": "process" }
            }
        }
    ]
}
```

- `configs` takes the first entry whose `nodeVersion` matches the running major, and a top-level `nodeVersion` must match it
- `"test": false` inside the `test` namespace keeps its options without turning on `--test`

## [03]-[PLACEMENT]

Each flag has the places Node reads it from:
- `NODE_OPTIONS` and Worker `execArgv` accept `--disable-warning`, `--import`, `--conditions`, `--enable-source-maps`, and module flags
- `--config-file`, `--process-timeout*`, `--report-on-process-timeout`, `--vfs-load`, and `--build-sea` go on the command line alone
- Command-line-only flags in `NODE_OPTIONS` or `nodeOptions` end the process with exit `9`
- Single executables take `--enable-source-maps` and every other launch flag from `sea.json` `execArgv` alone
- `--permission` and `--allow-*` go on the command line, where an inherited environment cannot change them
- `NODE_COMPILE_CACHE=<dir>` turns on the compile cache from the environment
