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
- Use `typescript:debugging` for reading the evidence

## [02]-[CONFIG_AND_GATES]

Configuration files hold runtime flags, and gates open a module or access:

| [INDEX] | [FLAG]                 | [EFFECT]                                                        |
| :-----: | :--------------------- | :-------------------------------------------------------------- |
|  [01]   | `--config-file=<path>` | Loads JSON runtime flags from a project config file             |
|  [02]   | `--no-strip-types`     | Disables built-in `amaro` TypeScript execution for JS-only runs |
|  [03]   | `--permission`         | Enables permission model; requires explicit `--allow-*` grants  |
|  [04]   | `--allow-fs-vfs`       | Grants `node:vfs` mount access under `--permission`             |
|  [05]   | `--vfs-load=<spec>`    | Pre-mounts a virtual filesystem provider before user code runs  |

`--config-file` reads `nodeOptions`, each key a flag without its dashes:

```json
{
    "nodeOptions": {
        "enable-source-maps": true,
        "report-on-fatalerror": true
    }
}
```

## [03]-[PLACEMENT]

Each flag has the places Node reads it from:
- `--config-file`, `--process-timeout*`, `--report-on-process-timeout`, `--vfs-load`, and `--build-sea` go on the command line alone
- Command line flags in `NODE_OPTIONS` or `nodeOptions` end the process with exit `9`
- `--permission` and `--allow-*` go on the command line, where an inherited environment cannot change them
- `NODE_COMPILE_CACHE=<dir>` turns on the compile cache from the environment
