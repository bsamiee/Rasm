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

- `--process-timeout` needs a unit (`ms`, `s`, `m`, `h`) and refuses `--inspect-publish-uid`, exiting `9` on either fault
- Use `typescript:debugging` for reading the evidence

## [02]-[CONFIG_AND_GATES]

Configuration files hold runtime flags, and gates open a module or access:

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

`--config-file` reads `nodeOptions`, each key a flag without its dashes:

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

Each flag has the places Node reads it from:
- `--config-file`, `--process-timeout*`, `--report-on-process-timeout`, `--vfs-load`, and `--build-sea` go on the command line alone
- Command line flags in `NODE_OPTIONS` or `nodeOptions` end the process with exit `9`
- `--permission` and `--allow-*` go on the command line, where an inherited environment cannot change them
- `--enable-source-maps` maps stacks of built output, and `setSourceMapsSupport` of `node:module` turns it on from code
- `NODE_COMPILE_CACHE=<dir>` or `enableCompileCache()` at startup reuses compiled bytecode between runs
