# [COMPILER]

Native Go `tsc` and `tsgo` toolchain, `tsconfig` layout, `@effect/tsgo` coupling, language features, type consolidation, and decorators ban.

## [01]-[COMPILER_AND_COUPLING]

`@typescript/native` aliases native `typescript` to supply binary `tsc` and its LSP, while `typescript` aliases the JS compiler API for Nx and tools loading `typescript` by name:

| [INDEX] | [PACKAGE]            | [ROLE]                                                      |
| :-----: | :------------------- | :---------------------------------------------------------- |
|  [01]   | `@typescript/native` | Native Go `tsc` and LSP binary                              |
|  [02]   | `typescript`         | JS compiler API for Nx and tools requiring `typescript`     |
|  [03]   | `@effect/tsgo`       | Effect LSP inlays, key checks, and Oxlint type-aware bridge |
|  [04]   | `tsrs`               | Type-aware Oxlint backend patched by `@effect/tsgo`         |

Coupling and configuration constraints:
- Root `prepare` runs `effect-tsgo patch --typescript --oxlint --tsrs`, keeping `@typescript/native`, `oxlint`, and `tsrs` aligned
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` serves LSP inlays while Oxlint owns Effect lints
- Programs opt into ambient types through `types`. The compiler loads none by default
- `tsconfig.base.json` sets `"composite": true`, `"outDir": "${configDir}/dist"`, `"target": "esnext"`, `"lib": ["esnext"]`
- `tsconfig.base.json` sets `"module": "nodenext"`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, and `noPropertyAccessFromIndexSignature`
- `tsconfig.base.json` sets `erasableSyntaxOnly`, `verbatimModuleSyntax`, `noImplicitOverride`, `noImplicitReturns`, and `skipLibCheck`
- Native `tsc` rejects removed options: `baseUrl`, `outFile`, `importsNotUsedAsValues`, `preserveValueImports`, `suppressImplicitAnyIndexErrors`
- Conformance (`tools/conformance/workspace/rule.ts`) rejects `"composite": false`, `compilerOptions.paths`, and redundant `include: ["**/*"]`
- Emitting configs omit `exclude` when every entry is a TypeScript default and keep `outDir` (`"dist"`) inside any explicit non-empty `exclude`
- Referenced private packages set `emitDeclarationOnly: true`, using `"outDir": "${configDir}/.types"` on multi-config web apps (`portfolio`)
- Private leaves and test suites outside `tests/support/**` set `noEmit: true`
- Base configs live at root `tsconfig.base.json`, `@rasm/uxp/tsconfig.base.json`, and `@rasm/claude-harness/tsconfig.base.json`

## [02]-[PARALLEL_FLAGS]

Native Go compiler flags control parallel checking, project reference builds, and CPU or memory profiling:

| [INDEX] | [FLAG]                                     | [EFFECT]                                                        |
| :-----: | :----------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `--checkers <n>`                           | Sets parallel type-checker goroutines per project               |
|  [02]   | `--builders <n>`                           | Sets parallel project-reference build workers under `--build`   |
|  [03]   | `--stopBuildOnErrors`                      | Stops `--build` after first project emitting errors             |
|  [04]   | `--pprofDir <dir>`                         | Writes Go `pprof` CPU and memory profiles for compiler analysis |
|  [05]   | `--disableDynamicImportExtensionRewriting` | Preserves `.ts` extensions in dynamic `import()` during emit    |

Flag behavior in workspace builds:
- `--checkers 1` isolates nondeterministic cache contention during profiling
- `--builders` parallelizes independent subtrees of `tsconfig.json` project references during `tsc --build`
- `--pprofDir` writes profiles inspectable with `go tool pprof` without recompiling `tsc`
- `--disableDynamicImportExtensionRewriting` preserves `.ts` dynamic `import()` specifiers when Node runs emitted files against source

## [03]-[PROGRAMMATIC_APIS]

`@typescript/native` replaces the monolithic `typescript` namespace with subpath exports backed by IPC to the Go binary or WASI WebAssembly:

| [INDEX] | [SUBPATH]                  | [EXPORTS]                                                                     |
| :-----: | :------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `@typescript/native/sync`  | Synchronous RPC client (`Snapshot`, `Program`, `Type`, `Symbol`, AST)         |
|  [02]   | `@typescript/native/async` | Asynchronous JSON-RPC client and transport for non-blocking tooling           |
|  [03]   | `@typescript/native/fs`    | Virtual file system callbacks passed across client snapshots                  |
|  [04]   | `@typescript/native/ast`   | AST nodes, `ast/is`, `ast/factory`, `ast/scanner`, `ast/visitor`, `ast/clone` |
|  [05]   | `@typescript/native/wasm`  | Experimental `wasip1/wasm` transport for browser and Worker hosts             |
|  [06]   | `@typescript/native/path`  | `RootedFilePath`, `RootedDirectoryPath`, URI conversions                      |
|  [07]   | `@typescript/native/proto` | Protocol types for custom transports                                          |

Content Mapper API (`schemas/contentmapper.schema.json`):
- JSON-RPC protocol mapping non-TS files (Markdown, SFCs, templates) to virtual TypeScript units inside native compiler and LSP
- Defines `initialize` (negotiates `locale` and `positionEncodings`), `openProject`, `closeProject`, and `transform`
- `transform` returns mapped TypeScript text, source-position tables, and diagnostics without spawning a JS compiler plugin

## [04]-[LANGUAGE_AND_LIBS]

Language features and library partitions in workspace builds:
- Ambient import attributes type `with { type: 'json' }` and custom attributes (`ImportAttributes`) across static and dynamic imports
- Source phase imports (`import source mod from './file.wasm'`) type `WebAssembly.Module` bindings without instantiating module exports
- `erasableSyntaxOnly: true` forbids `enum`, runtime `namespace`, and parameter properties so Node strips types unchanged
- `verbatimModuleSyntax: true` enforces explicit `import type` and implies `isolatedModules`
- `lib: ["esnext"]` declares stage-3 globals target engines can lack (`Iterator.prototype.chunks`, `Promise.allKeyed`); probe before use

## [05]-[TYPE_CONSOLIDATION]

Derive types from existing declarations and select runtime codecs and constructors for caller behavior:

| [INDEX] | [CONSTRUCT]             | [USE]                                                                             |
| :-----: | :---------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `Schema.Opaque<Self>()` | Named type for an existing schema, without changing its decoded values            |
|  [02]   | `Schema.Class<Self>`    | Domain records holding getters, methods, or `Equal`/`Hash` value semantics        |
|  [03]   | `VariantSchema`         | Multi-variant shapes (`select`, `insert`, `update`, `json`) from one table        |
|  [04]   | `Model.Class<Self>`     | SQL and JSON variant models built on `VariantSchema` (`effect/schema`)            |
|  [05]   | `Newtype.Newtype<K, A>` | Zero-overhead nominal scalar types with `makeIso`, `makeOrder`, `makeEquivalence` |
|  [06]   | `Data.TaggedEnum.Value` | Extracts one case of a `Data.TaggedEnum` without repeating field types            |

Type-checker performance and variance mechanics in native Go checking (`relater.go`):
- `interface` declarations cache member tables by symbol identity, avoiding structural re-expansion on wide intersections
- `type` aliases inline local shapes; Oxlint sets `consistent-type-definitions: "off"` and bans `Readonly<{ ... }>` wrappers
- Explicit variance annotations (`in`, `out`, `in out`) on generic types skip structural probing during assignability checks
- `<const T>` type parameters infer readonly tuples and literal fields at call sites without caller `as const` assertions
- `NoInfer<T>` blocks an inference site from widening a type parameter constrained by a primary argument (`defaultValue: NoInfer<T>`)
- `as const satisfies Record<Union, Row>` proves exhaustiveness over a union while keeping literal keys and row types
- Method syntax inside lookup tables (`run(input: Case): Output`) enables bivariant per-case narrowing; `method-signature-style` stays `"off"`

## [06]-[DECORATORS_VERDICT]

TC39 Stage 3 decorators stay forbidden in Rasm source code:
- Node throws `SyntaxError: Invalid or unexpected token` on `@d class A {}` and omits `Symbol.metadata`
- Vite/Rolldown/Oxc emits Stage 3 `@d class A {}` unlowered under default settings, crashing Node and browsers at parse time
- `tsc` under `target: "esnext"` leaves Stage 3 decorators unlowered; `experimentalDecorators` reverts to incompatible non-standard semantics
- Functional Effect replaces every decorator job: `Effect.fn` traces, `Context.Service` + `Layer` injects, `Schema` validates, `Match` dispatches
