# [COMPILER]

Native Go `tsc` and `tsgo` toolchain, `tsconfig` layout, `@effect/tsgo` coupling, language features, checker cost, and decorators ban.

## [01]-[COMPILER_AND_COUPLING]

`@typescript/native` supplies the native `tsc` binary and LSP, and `typescript` supplies the classic JS compiler API to packages that load it by name:

| [INDEX] | [PACKAGE]            | [ROLE]                                                                 |
| :-----: | :------------------- | :--------------------------------------------------------------------- |
|  [01]   | `@typescript/native` | Native Go `tsc`, LSP, and IPC API                                      |
|  [02]   | `typescript`         | TypeScript 6.0 (`npm:@typescript/typescript6`) for classic-API loaders |
|  [03]   | `@effect/tsgo`       | Effect LSP inlays, key checks, and Oxlint type-aware bridge            |
|  [04]   | `tsrs`               | Type-aware Oxlint backend patched by `@effect/tsgo`                    |

Classic-API loaders are `@nx/eslint-plugin` through `@nx/oxlint` (peer `^5.8.0 || ^6.0.0`), `@typescript-eslint/*`, `@pulumi/pulumi` (peer `>= 3.8.3 < 7`), and `@nx/js` paths calling `requireClassicTypescript`, while Nx core reads `@typescript/native` >= 7.1 through `nx/dist/src/plugins/js/utils/typescript-backend.js`.

Coupling and configuration constraints:
- Every importer declaring `@typescript/native` also declares `typescript`, so the optional `nx` peer binds 6.0 there and not the alias
- `@effect/tsgo`, `@typescript/native`, `oxlint`, and `tsrs` move together to releases `@effect/tsgo` supports
- `@rasm/nx-typescript` `supported` reads those releases from `components` of `lib/upstream.json` in `@effect/tsgo-<platform>`, keyed by registry name
- Root `prepare` runs `effect-tsgo patch --typescript --oxlint --tsrs`
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` serves LSP inlays while Oxlint owns Effect lints
- Programs opt into ambient types through `types`, as the compiler loads none by default
- Native `tsc` rejects removed options: `baseUrl`, `outFile`, `importsNotUsedAsValues`, `preserveValueImports`, `suppressImplicitAnyIndexErrors`
- Conformance (`tools/conformance/typescript/rule.ts`) rejects `"composite": false`, `compilerOptions.paths`, and redundant `include: ["**/*"]`
- Emitting configs omit `exclude` when every entry is a TypeScript default and keep `outDir` (`"dist"`) inside any explicit non-empty `exclude`
- Referenced private programs set `emitDeclarationOnly: true`. `hooks` and `portfolio` use `${configDir}/.types` to separate types from bundles
- Private leaves and test suites outside `tests/support/**` set `noEmit: true`
- UXP programs extend the root `tsconfig.base.json` followed by `@rasm/uxp/tsconfig.base.json`
- Claude hooks and tests extend `libs/typescript/ai/claude-harness/tsconfig.base.json` by relative path for Rolldown and Vitest workspace resolution
- `@rasm/uxp/tsconfig.base.json` is published and self-contained, extending nothing outside its tarball
- Package solution configs (`"files": []` and `references`) extend the base, whose `composite` TS6306 requires of a referenced project and whose `outDir` holds their build info
- Root `tsconfig.json` extends the base for `@nx/js` solution detection

## [02]-[PARALLEL_FLAGS]

Native Go compiler flags control parallel checking, project reference builds, and CPU or memory profiling:

| [INDEX] | [FLAG]                | [EFFECT]                                                        |
| :-----: | :-------------------- | :-------------------------------------------------------------- |
|  [01]   | `--checkers <n>`      | Sets parallel type-checker goroutines per project               |
|  [02]   | `--builders <n>`      | Sets parallel project-reference build workers under `--build`   |
|  [03]   | `--stopBuildOnErrors` | Skips downstream projects after an upstream project fails       |
|  [04]   | `--pprofDir <dir>`    | Writes Go `pprof` CPU and memory profiles for compiler analysis |
|  [05]   | `--singleThreaded`    | Runs the whole compiler on one thread                           |
|  [06]   | `--quiet`             | Prints no diagnostics                                           |

Flag behavior in workspace builds:
- `--checkers 1` or `--singleThreaded` isolates nondeterministic cache contention during profiling
- Nx targets run `tsc -p` per program in reference order, as `--build` also builds referenced projects inside the task
- `--build` skips a program whose sources predate its build information, though a dependency changed
- Build targets with a separate `outDir` remove earlier outputs and build information first, so deleted sources leave no emit
- `--pprofDir` writes profiles inspectable with `go tool pprof` without recompiling `tsc`
- `rewriteRelativeImportExtensions` stays unset, as it rejects `#/` specifiers (TS2877), so `--disableDynamicImportExtensionRewriting` acts on nothing

## [03]-[PROGRAMMATIC_APIS]

`@typescript/native` replaces the monolithic `typescript` namespace with subpath exports backed by IPC to the Go binary or WASI WebAssembly:

| [INDEX] | [SUBPATH]                                   | [EXPORTS]                                                                                  |
| :-----: | :------------------------------------------ | :----------------------------------------------------------------------------------------- |
|  [01]   | `@typescript/native/sync`                   | Synchronous RPC client (`Snapshot`, `Program`, `Type`, `Symbol`, AST)                      |
|  [02]   | `@typescript/native/async`                  | Asynchronous JSON-RPC client for non-blocking tooling                                      |
|  [03]   | `@typescript/native/{sync,async}/transport` | Transports of each client for custom hosts                                                 |
|  [04]   | `@typescript/native/fs`                     | Virtual file system callbacks passed across client snapshots                               |
|  [05]   | `@typescript/native/ast`                    | AST nodes, `ast/is`, `ast/factory`, `ast/scanner`, `ast/visitor`, `ast/clone`, `ast/utils` |
|  [06]   | `@typescript/native/wasm`                   | Experimental `wasip1/wasm` transport for browser and Worker hosts                          |
|  [07]   | `@typescript/native/path`                   | `RootedFilePath`, `RootedDirectoryPath`, URI conversions                                   |
|  [08]   | `@typescript/native/proto`                  | Protocol types for custom transports                                                       |
|  [09]   | `@typescript/native/vscode`                 | VS Code extension API of the native language server                                        |
|  [10]   | `@typescript/native/schemas/*.json`         | `tsconfig`, `jsconfig`, `compileroptions`, and `contentmapper` JSON schemas                |

Content Mapper API (`schemas/contentmapper.schema.json`):
- JSON-RPC protocol mapping non-TS files (Markdown, SFCs, templates) to virtual TypeScript units inside native compiler and LSP
- Defines `initialize` (negotiates `locale` and `positionEncodings`), `openProject`, `closeProject`, and `transform`
- `transform` returns mapped TypeScript text, source-position tables, and diagnostics without spawning a JS compiler plugin
- Top-level tsconfig key `contentMappers` lists mapper packages (`package`, `extensions`, `include`, `outputExtensions`), gated by `--runExternalCode`

## [04]-[LANGUAGE_AND_LIBS]

Language features and library partitions in workspace builds:
- Ambient import attributes type `with { type: 'json' }` and custom attributes (`ImportAttributes`) across static and dynamic imports
- Source phase imports (`import source mod from './file.wasm'`) type `WebAssembly.Module` bindings without instantiating module exports
- `erasableSyntaxOnly: true` forbids `enum`, runtime `namespace`, and parameter properties so Node strips types unchanged
- `verbatimModuleSyntax: true` enforces explicit `import type` and implies `isolatedModules`
- `lib: ["esnext"]` declares stage-3 globals target engines can lack (`Iterator.prototype.chunks`, `Promise.allKeyed`)

## [05]-[CHECKER_COST]

Native Go checking (`relater.go`) compares types at a cost each declaration form sets:
- `interface` declarations cache member tables by symbol identity, where intersections expand structurally at each comparison
- Variance annotations (`in`, `out`, `in out`) on generic types skip structural probing during assignability checks
- Method syntax inside lookup tables (`run(input: Case): Output`) compares parameters bivariantly, so `method-signature-style` stays `"off"`

## [06]-[DECORATORS_VERDICT]

TC39 Stage 3 decorators stay forbidden in Rasm source code:
- Node throws `SyntaxError: Invalid or unexpected token` on `@d class A {}` and omits `Symbol.metadata`
- Vite/Rolldown/Oxc emits Stage 3 `@d class A {}` unlowered under default settings, crashing Node and browsers at parse time
- `tsc` under `target: "esnext"` leaves Stage 3 decorators unlowered; `experimentalDecorators` reverts to incompatible non-standard semantics
- Functional Effect replaces every decorator job: `Effect.fn` traces, `Context.Service` + `Layer` injects, `Schema` validates, `Match` dispatches
