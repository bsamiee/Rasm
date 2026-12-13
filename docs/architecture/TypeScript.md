# [TYPESCRIPT]

Categories, package boundaries, and module surface of `libs/typescript/`.

## [01]-[CATEGORIES]

Packages sit at `libs/typescript/<category>/<package>/` under these categories:

| [INDEX] | [CATEGORY]      | [FIELD]                                                           |
| :-----: | :-------------- | :---------------------------------------------------------------- |
|  [01]   | `adobe`         | UXP and ExtendScript runtimes and Adobe application object models |
|  [02]   | `ai`            | Model protocols, agent harnesses, and tool servers                |
|  [03]   | `data`          | Databases and object storage                                      |
|  [04]   | `developer`     | Nx plugin SDK and bundler builds                                  |
|  [05]   | `documents`     | Document formats and rendering                                    |
|  [06]   | `graphics`      | Color spaces, iconography, and 2D vector geometry                 |
|  [07]   | `macos`         | Automation clients and Darwin calls of macOS                      |
|  [08]   | `messaging`     | Event envelopes, schema registries, chat platforms, and webhooks  |
|  [09]   | `network`       | Transport protocols and their clients                             |
|  [10]   | `observability` | Logs, traces, and metrics                                         |
|  [11]   | `system`        | Processes, shells, and terminal UI                                |
|  [12]   | `typography`    | OpenType shaping, Unicode segmentation, and typesetting           |
|  [13]   | `web`           | Browser and web-server capability                                 |

`adobe` nests one level deeper: `adobe/platform/<package>/` holds host runtimes every application shares, and `adobe/applications/<package>/` one application's object model.

## [02]-[PACKAGES]

Packages join through `pnpm-workspace.yaml` globs, and [TypeScript](../TypeScript.md) holds manifests and publishing:
- Package roots hold package-wide models and `errors.ts`, and domain folders group related modules
- `exports` maps each public module to its own file, and private modules stay out of `exports`, imported through `#/<path>`
- Consumers import each public module from its own subpath
- Node-only code sits in `<concept>.node.ts` beside the concept it serves
- Build plugins of one domain sit in that domain's package as a `vite.node` subpath, and bundler capability every package shares in `@rasm/vite`
- Generated WebAssembly bindings are Nx `codegen` outputs, exported from `dist/` with `types` for `.d.mts` and `default` for `.mjs`
- Domain errors map to HTTP status and problem responses at the server boundary through `@rasm/http/message/problem`

## [03]-[ENFORCEMENT]

| [INDEX] | [CHECK]                    | [REFUSES]                                                                 | [SOURCE]                      |
| :-----: | :------------------------- | :------------------------------------------------------------------------ | :---------------------------- |
|  [01]   | `typescript`               | Exports not 1:1 with files, manifests without `sideEffects`, `web/` names | `nx.json` `conformance.rules` |
|  [02]   | `boundaries`               | Public packages depending on private ones                                 | `nx.json` `conformance.rules` |
|  [03]   | `rasm/no-reexport`         | Modules re-exporting another module                                       | `.config/oxlint.config.ts`    |
|  [04]   | `import/no-nodejs-modules` | Node built-ins outside `*.node.ts` in packages other runtimes load        | `.config/oxlint.config.ts`    |
