# [TYPESCRIPT]

Architecture of libraries under `libs/typescript/`.

## [01]-[TAXONOMY]

Place each library at `libs/typescript/<category>/<package>/`. Adobe packages use `adobe/platform/<package>/` for shared host capabilities and `adobe/applications/<package>/` for application bindings.

| [INDEX] | [CATEGORY]      | [PACKAGES]                                                          | [BOUNDARY]                                     |
| :-----: | :-------------- | :------------------------------------------------------------------ | :--------------------------------------------- |
|  [01]   | `adobe`         | `platform/*`, `applications/*`                                      | Adobe SDKs, UXP, ExtendScript, object model    |
|  [02]   | `ai`            | `automation-tools`, `claude-harness`, `mcp`                         | Model protocols, harnesses, tool schemas       |
|  [03]   | `data`          | `database`, `errors`, `format`, `object-storage`, `quran`, `search` | Schemas, codecs, errors, storage, corpora      |
|  [04]   | `developer`     | `nx`, `vite`                                                        | Build plugins, workspace tools, bundlers       |
|  [05]   | `documents`     | `pdf`                                                               | Document formats and rendering                 |
|  [06]   | `graphics`      | `color`, `iconography`, `vector`                                    | Color spaces, icons, 2D paths                  |
|  [07]   | `macos`         | `automation`, `darwin`                                              | Host automation and Darwin FFI                 |
|  [08]   | `messaging`     | `chat`, `cloudevents`, `schema-registry`, `webhooks`                | Event envelopes, chat platforms, webhooks      |
|  [09]   | `network`       | `http`, `rpc`, `ssh`                                                | Transport protocols and clients                |
|  [10]   | `observability` | `telemetry`                                                         | Logs, traces, metrics, source maps             |
|  [11]   | `system`        | `process`, `shell`, `tui`                                           | OS processes, shells, terminal UI              |
|  [12]   | `typography`    | `harfbuzz`, `icu`, `typesetting`                                    | OpenType shaping, Unicode segmentation, layout |
|  [13]   | `web`           | `extension`, `hosting`, `media`, `ui`                               | Extensions, web servers, media, web UI         |

## [02]-[PROMOTION]

Use a package's domain and distribution requirements to choose its boundary.

| [INDEX] | [ACTION]         | [CONDITION]                                        | [EXAMPLE]                                            |
| :-----: | :--------------- | :------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Create category  | Shared domain has no category                      | First CAD codec opens `interchange/`                 |
|  [02]   | Promote category | Nested grouping mixes categories with packages     | `typography/` holds `harfbuzz`, `icu`, `typesetting` |
|  [03]   | Split package    | Distinct runtime, build artifact, or license       | Emscripten HarfBuzz and Rust ICU WebAssembly         |
|  [04]   | Merge into owner | Thin package needs no independent build or release | Hyphenation generator and tables in `typesetting/`   |
|  [05]   | Remove subfolder | Single file with no separate domain boundary       | Single `document.ts` moves to root                   |
|  [06]   | Rename folder    | Name repeats parent category                       | `typography/typesetting` names its concern           |

Keep package names and public subpaths when moving directories (`@rasm/typography` in `typography/typesetting/`).

## [03]-[PACKAGE_LAYOUT]

Keep product-specific decisions in consumers. Each library exposes its domain behavior through package subpaths and declares the dependencies an outside consumer needs.

- Keep single-concept packages flat (`data/format`)
- Put package-wide models and errors at root. Group related modules in domain folders (`system/process/{child,posix}`)
- Keep private modules in their owning domain folder and omit them from `exports`. Import them through `#/<path>`
- Keep domain-specific build plugins with their owning libraries (`@rasm/web-extension/vite.node`, `@rasm/uxp/vite.node`)
- Keep shared bundler capabilities in `@rasm/vite`
- Declare generated WebAssembly bindings as Nx `codegen` outputs (`@rasm/harfbuzz`, `@rasm/icu`)
- Export generated bindings from `dist/` with `types` for `.d.mts`, `default` for `.mjs`, and subpaths for runtime assets
- Use [TypeScript workspace guidance](../TypeScript.md) for manifests and publishing

## [04]-[MODULE_EXPORTS]

- Export one name per module and expose related operations as members of its model
- Export related `Schema.Class`, `Schema.TaggedClass`, or `Schema.Opaque` declarations together when they form one model
- Keep Nx version actions and their named lifecycle hooks together in `version-actions.ts`
- Import public operations directly from their owning subpath
- Generalize an existing model to add domain cases or operations
- Inline single-reader declarations when their type and evaluation scope stay the same
- Describe a schema where an MCP, OpenAPI, or CLI consumer reads its description
- Use [Naming](../Naming.md) for file and symbol names and [Functional TypeScript](../functional/TypeScript.md) for domain models and expressions

## [05]-[ERRORS]

- Extend `ReasonError.tagged<Self>()('<Name>Error', cases)` from `@rasm/errors/reason` for a domain error with a subject and tagged reasons
- Use inherited `of` to construct the error or `from` to map a cause. Override static `describe` to format domain values
- Use `Schema.TaggedError` when an error needs its own encoded fields
- Define client error contracts with `Schema.TaggedError` and omit diagnostic causes from their encoded shape
- Reuse `ReasonError.format` and `ReasonError.attributes` when a separate error schema shares `subject` and `reason` fields
- Customize reporting through `ErrorReporter` prototype getters. `ReasonError` defaults to `Error` severity and ignores `Info` severity
- Map domain errors to HTTP status and RFC 9457 responses at the server boundary (`@rasm/http/message/problem`)

## [06]-[ENFORCEMENT]

- Nx Conformance runs `boundaries` on project dependencies and `typescript` on manifests and tsconfigs
- TypeScript conformance checks path references, public export maps, and package names under `libs/typescript/web/`
- `hk` step `typescript-paths` rejects reserved file and folder names in matching changed paths
- Oxlint checks filename casing with `unicorn/filename-case` and module declarations with `@rasm/oxlint`
- Use [TypeScript quality guidance](../typescript/Quality.md) for compiler, lint, dependency, and archive checks
