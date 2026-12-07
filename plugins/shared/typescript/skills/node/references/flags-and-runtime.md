# [NODE_FLAGS_AND_RUNTIME]

CLI flags, process timeout guards, configuration files, permission gates, and source-map controls on Node.

## [01]-[TIMEOUT_AND_REPORTS]

| [INDEX] | [FLAG]                            | [EFFECT]                                                             |
| :-----: | :-------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `--process-timeout=<duration>`    | Prints active handles after duration (`30s`, `60000ms`), exits `124` |
|  [02]   | `--process-timeout-worker-stacks` | Prints worker thread stacks when `--process-timeout` expires         |
|  [03]   | `--report-on-process-timeout`     | Writes diagnostic JSON report when `--process-timeout` expires       |
|  [04]   | `--report-on-fatalerror`          | Writes diagnostic report on V8 OOM or native fatal errors            |
|  [05]   | `--report-directory=<dir>`        | Routes diagnostic JSON reports into dedicated output directory       |

- Supply an explicit unit (`ms`, `s`, `m`, `h`) to `--process-timeout=<duration>`; unitless integers exit with code `9`
- Never combine `--process-timeout` with `--inspect-publish-uid`; Node refuses startup when both flags appear together
- Use `typescript:debugging` for hang, crash, and diagnostic report triage workflows

## [02]-[CONFIG_AND_GATES]

| [INDEX] | [FLAG]                       | [EFFECT]                                                        |
| :-----: | :--------------------------- | :-------------------------------------------------------------- |
|  [01]   | `--config-file=<path>`       | Loads JSON runtime flags from a project config file             |
|  [02]   | `--no-strip-types`           | Disables built-in `amaro` TypeScript execution for JS-only runs |
|  [03]   | `--permission`               | Enables permission model; requires explicit `--allow-*` grants  |
|  [04]   | `--allow-ffi`                | Grants `node:ffi` dynamic library access under `--permission`   |
|  [05]   | `--allow-fs-vfs`             | Grants `node:vfs` mount access under `--permission`             |
|  [06]   | `--vfs-load=<spec>`          | Pre-mounts a virtual filesystem provider before user code runs  |
|  [07]   | `--experimental-stream-iter` | Enables `node:stream/iter` pull and push iterator streams       |
|  [08]   | `--experimental-bench`       | Enables `node:bench` microbenchmark runner                      |
|  [09]   | `--build-sea=<config.json>`  | Packages single-executable binary from JSON manifest            |

```json
{
    "nodeOptions": {
        "enable-source-maps": true,
        "report-on-fatalerror": true,
        "permission": true
    }
}
```

## [03]-[PLACEMENT_AND_MAPS]

- Pass CLI-only flags (`--config-file`, `--process-timeout*`, `--report-on-process-timeout`, `--vfs-load`, `--build-sea`) on the command line
- Node exits with code `9` when CLI-only flags appear in `NODE_OPTIONS` or inside `nodeOptions` in a `--config-file` JSON file
- Node accepts `--permission` and `--allow-*` in both CLI and `NODE_OPTIONS`; prefer CLI arguments to prevent environment tampering
- Enable `--enable-source-maps` or `setSourceMapsSupport` from `node:module` to resolve ECMA-426 scope names in stacks and `findSourceMap`
- Set `NODE_COMPILE_CACHE=<dir>` or call `enableCompileCache()` from `node:module` at CLI startup to reuse V8 bytecode across runs
