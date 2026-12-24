# [COMPILER]

Native Go `tsc` and `tsgo` toolchain, `@effect/tsgo` coupling, compiler flags and APIs, library declarations, checker cost, and decorators ban.

## [01]-[COMPILER_AND_COUPLING]

`@typescript/native` supplies the native `tsc` binary and LSP, and `typescript` supplies the classic JS compiler API to packages that load it by name:

| [INDEX] | [PACKAGE]            | [ROLE]                                                                 |
| :-----: | :------------------- | :--------------------------------------------------------------------- |
|  [01]   | `@typescript/native` | Native Go `tsc`, LSP, and IPC API                                      |
|  [02]   | `typescript`         | TypeScript 6.0 (`npm:@typescript/typescript6`) for classic-API loaders |
|  [03]   | `@effect/tsgo`       | Effect LSP inlays, key checks, and Oxlint type-aware bridge            |
|  [04]   | `tsrs`               | Type-aware Oxlint backend patched by `@effect/tsgo`                    |

Classic-API loaders are the emit list of `@rasm/nx-typescript:build`, `@nx/eslint-plugin` through `@nx/oxlint` (peer `^5.8.0 || ^6.0.0`), `@typescript-eslint/*`, `@pulumi/pulumi` (peer `>= 3.8.3 < 7`), and `@nx/js` paths calling `requireClassicTypescript`, while Nx core reads `@typescript/native` >= 7.1 through `nx/dist/src/plugins/js/utils/typescript-backend.js`.

Coupling and configuration constraints:
- Every pnpm workspace member declaring `@typescript/native` also declares `typescript`, so the optional `nx` peer binds 6.0 there and not the alias
- `@effect/tsgo`, `@typescript/native`, `oxlint`, and `tsrs` move together to releases `@effect/tsgo` supports
- `@rasm/nx-typescript` `supported` reads those releases from `components` of `lib/upstream.json` in `@effect/tsgo-<platform>`, keyed by registry name
- Root `prepare` runs `effect-tsgo patch --typescript --oxlint --tsrs` on the packages every checkout shares
- `.config/patches/pnpm/@effect__tsgo@*.patch` puts each replacement in place by one rename, as checkouts patch and read one file at once
- `npm:@effect/tsgo/replacements/<tool>` keys each replaced file by provider and tool release where it equals the provider's copy, by digest otherwise
- Tasks naming a patched tool hash that node, so systems installing equal releases share their keys
- `.config/typescript/base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` serves LSP inlays while Oxlint owns Effect lints
- Native `tsc` rejects removed options: `baseUrl`, `outFile`, `importsNotUsedAsValues`, `preserveValueImports`, `suppressImplicitAnyIndexErrors`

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
- Nx opens one `@typescript/native/async` process per compiler and solution in each batch. Its programs share the syntax trees of open snapshots
- One checker per program takes the least CPU, as each checker checks shared declarations again
- Programs diagnose the files they are asked for. `tsc -p` also checks every workspace source its files import
- `getGlobalDiagnostics` alone reports a missing global type (TS2318), and declaration emit returns its own diagnostics
- In-memory programs resolve `projectReferences` to sources unless `disableSourceOfProjectReferenceRedirect` sends them to declarations
- Snapshots take configs from a file system layer, so a package needs no config on disk to be referenced
- TS6307 marks an import of a file no referenced config lists. Files a reference lists count as checked there
- Parsed options restate `@effect/language-service` settings under `Effect`, which reports its rules unless a program drops the key
- Closing one snapshot can break another reading a config whose base extends a further one, so configs of a layer extend nothing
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
