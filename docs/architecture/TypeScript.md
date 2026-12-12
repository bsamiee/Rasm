# [TYPESCRIPT]

Package taxonomy, category promotion, layout, naming, API reduction, errors, and workspace checks for `libs/typescript/`.

## [01]-[TAXONOMY]

TypeScript libraries use uniform 2-level paths, `libs/typescript/<category>/<package>/`, with one classification axis per directory level. One nested group stands under `adobe/`, separating `adobe/platform/*` primitives from `adobe/applications/*` host bindings.

| [INDEX] | [CATEGORY]      | [PACKAGES]                                                          | [BOUNDARY]                                  |
| :-----: | :-------------- | :------------------------------------------------------------------ | :------------------------------------------ |
|  [01]   | `adobe`         | `platform/*`, `applications/*`                                      | Adobe SDKs, UXP, ExtendScript, object model |
|  [02]   | `ai`            | `automation-tools`, `claude-harness`, `mcp`                         | Model protocols, harnesses, tool schemas    |
|  [03]   | `data`          | `database`, `errors`, `format`, `object-storage`, `quran`, `search` | Schemas, codecs, errors, storage, corpora   |
|  [04]   | `developer`     | `nx`, `vite`                                                        | Build plugins, Nx workspace tools, bundlers |
|  [05]   | `documents`     | `pdf`                                                               | Document formats and rendering              |
|  [06]   | `graphics`      | `color`, `iconography`, `vector`                                    | Color spaces, icons, 2D paths               |
|  [07]   | `macos`         | `automation`, `darwin`                                              | Host automation on macOS and Darwin FFI     |
|  [08]   | `messaging`     | `chat`, `cloudevents`, `schema-registry`, `webhooks`                | Event envelopes, chat platforms, webhooks   |
|  [09]   | `network`       | `http`, `rpc`, `ssh`                                                | Transport protocols and clients             |
|  [10]   | `observability` | `telemetry`                                                         | Logs, traces, metrics, source maps          |
|  [11]   | `system`        | `process`, `shell`, `tui`                                           | OS processes, shells, terminal UI           |
|  [12]   | `typography`    | `harfbuzz`, `icu`, `typesetting`                                    | OpenType shaping, ICU breaks, line layout   |
|  [13]   | `web`           | `extension`, `hosting`, `media`, `ui`                               | Extensions, web servers, media, web UI      |

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`) with language-specific domains (`adobe`, `ai`). Mechanism buckets (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`) are banned at every level.

## [02]-[PROMOTION]

Folder restructuring follows objective boundary tests in place of file count guesses:

| [INDEX] | [ACTION]        | [CONDITION]                                         | [EXAMPLE]                                              |
| :-----: | :-------------- | :-------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Create category | Package enters an unrepresented shared domain       | First CAD codec opens `interchange/`, never `runtime/` |
|  [02]   | Promote nested  | Nesting mixes category and package axes             | `graphics/typography/*` -> `typography/*`              |
|  [03]   | Split package   | Unit differs in runtime, WASM binary, or license    | `harfbuzz` (Emscripten), `icu` (Rust), `typesetting`   |
|  [04]   | Fold into owner | Package holds one thin file without own build needs | `graphics/hyphenation` -> `typesetting/hyphenation/`   |
|  [05]   | Dissolve folder | Subfolder inside a package holds one file           | Single-file `document/` moves up one level             |
|  [06]   | Rename folder   | Name repeats parent or uses a banned mechanism term | `typography/typography` -> `typography/typesetting`    |

Promotion of `typography/` applies each test together:
- Nesting `graphics/typography/{typesetting,harfbuzz,icu}` beside `graphics/color` mixes axes on one level, promoting `typography/` to top level
- Folder `typography/typesetting` avoids repeating `typography/` while keeping published npm name `@rasm/typography`
- Siblings `harfbuzz` (MIT, Emscripten WASM) and `icu` (`Unicode-3.0`, Rust WASM) stay separate packages for distinct artifacts and licenses
- Single-file `graphics/hyphenation` folds into `typography/typesetting/hyphenation/` with its generated tables, deleting duplicate emits
- Category `graphics/` holds visual packages alone (`color`, `iconography`, `vector`)

## [03]-[PACKAGE_LAYOUT]

Each library under `libs/typescript/<category>/<package>/` stands as a publishable SDK free of product names, consumer paths, or app literals.

Single-concept packages remain flat at package root (`data/errors`, `data/format`, `data/search`, `developer/vite`). Multi-concern packages place package-wide foundation modules at root (`errors.ts`, `tree.ts`, `shell.ts`, `app.ts`, `mount.ts`) and group cohesive clusters of sibling files into domain subfolders:

```text
libs/typescript/system/process/
├── package.json
├── tsconfig.json
├── errors.ts          # ExitError (package-wide error model)
├── tree.ts            # ProcessTree (package-wide root model)
├── child/
│   ├── run.ts
│   └── spawn.ts
└── posix/
    ├── errno.ts
    └── signal.ts
```

Encapsulation uses native Node ESM manifest controls:
- `package.json` sets `"type": "module"`, `"sideEffects": false` (or explicit side-effect globs), omitting `main`, `module`, and `types`
- `imports` maps `"#/*": "./*.ts"` and explicit `.json`, `.css`, or `.svg` asset entries, matching `"./dist/*.js"` in `publishConfig.imports`
- `exports` lists closed 1:1 subpaths (`"./a/b": "./a/b.ts"` -> `"./dist/a/b.js"` in `publishConfig`), sorted with `"./package.json"` last
- Package-private modules sit in their owning domain folder, stay out of `exports`, and import internally via `#/<path>` with zero `../` walks
- Runtime suffixes (`.node.ts`, `.worker.ts`, `.es5.ts`) appear only in multi-runtime packages and export 1:1; pure-Node packages omit `.node.ts`
- `src/`, `internal/`, `index.ts` barrels, and `.shared.ts` files stay banned

## [04]-[NAMING_AND_EXPORTS]

File, folder, and export names derive from field terms and enforce one export per module:
- Files use `kebab-case.ts` and export one primary value or type symbol; companion types share the value name through declaration merging
- Multi-schema model files exporting cohesive `Schema.{Class,TaggedClass,Opaque}` classes are the sole multi-export exception
- Child paths omit words stated by parent category or package (`process/tree.ts`, never `process/process-tree.ts`; `style/character.ts`)
- Domain-owned build plugins sit in their owning library (`@rasm/web-extension/vite.node`, `@rasm/uxp/vite.node`), keeping `@rasm/vite` vendor-free
- Coined terms (`wire`, `admit`, `stance`, `bridge`, `serde`, `paper`, `contract`, `raw`, `settle`) and `shared`/`utils`/`types` stay banned

## [05]-[API_REDUCTION]

Library growth adds capability by generalizing models in place of multiplying wrappers, aliases, or single-use declarations:

| [INDEX] | [BLOAT_PATTERN]                                | [REBUILD]                                                                |
| :-----: | :--------------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | Paired `const X = Schema.Struct` + `type X`    | Single `class X extends Schema.Opaque<X>()(Schema.Struct({ ... })) {}`   |
|  [02]   | Private single-use helper, type, or constant   | Inline directly into its sole reader                                     |
|  [03]   | Exported forwarder or re-export barrel         | Import directly from owning module                                       |
|  [04]   | `const a = b` alias or `import { x as y }`     | Use original symbol name                                                 |
|  [05]   | `Readonly<{ ... }>` around object type literal | Put `readonly` modifiers directly on properties                          |
|  [06]   | Unread `Schema.annotate({ description })`      | Keep descriptions only where MCP, OpenAPI, or CLI schema sinks read them |
|  [07]   | Imperative `let`, loops, `else`, `try/catch`   | `pipe`, `flow`, `Match`, `Filter`, `Option`, `Result`, `Array`, `Stream` |

## [06]-[ERRORS]

Every error module is named `errors.ts`, and every exported symbol in `errors.ts` ends with `Error` (`error.ts`, `failure.ts`, `failures.ts` stay banned):
- Domain errors extend `ReasonError.tagged<Self>()('<Name>Error', { ... })` from `@rasm/errors/reason`, their cases as the only required argument
- `ReasonError` supplies `of`, `from`, `message`, OTel attributes, and reporter settings, and a class overrides `severity` and `describe` as needed
- Errors sent to clients extend `Schema.TaggedError` with no `cause` field, reading `ReasonError.{format,attributes}`
- Names state exact domain scope (`ExitError`, `ReconciliationError`, `HttpSecurityError`) without colliding with native Effect errors
- Error modules remain transport-agnostic; HTTP status and RFC 9457 problem mapping sit at server boundaries (`@rasm/http/message/problem`)
- Severity and telemetry hooks use prototype getters (`override get [ErrorReporter.severity]()`) in place of instance fields

## [07]-[ENFORCEMENT]

Every structural rule maps to one automated checker reporting errors with zero disable directives respected:

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                      |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `oxlint`                     | `single-export`, `error-class-name`, `no-imperative`, `no-forwarded-member`, `no-reexport` |
|  [02]   | `nx conformance:check`       | Shared categories, zero `src/`/`internal/`/`index.ts`, 1:1 `exports`, `@rasm/web-*`        |
|  [03]   | `knip`                       | Unused files, exports, dependencies, `#/*` keys, static and dynamic cycles                 |
|  [04]   | `publint --strict`           | Packed tarball `exports`, `imports`, and ESM resolution parity                             |
|  [05]   | `hk`                         | Paths stating no concept (`src/`, `internal/`, `index.ts`, `error.ts`), file name casing   |
|  [06]   | `tsc` (`@typescript/native`) | Strict checking, `erasableSyntaxOnly`, `verbatimModuleSyntax`, project references          |
