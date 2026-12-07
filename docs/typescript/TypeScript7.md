# [TYPESCRIPT_7]

TypeScript 7 native Go compiler, `@effect/tsgo` coupling, programmatic APIs, language features, type consolidation, and decorators status.

## [01]-[COMPILER_AND_COUPLING]

`@typescript/native` aliases `npm:typescript@7.1.1-rc` to supply binary `tsc` and its language server, while `typescript` aliases `npm:@typescript/typescript6@6.0.2` for tools loading the JS compiler API (Nx core and `@nx/js`):

| [INDEX] | [PACKAGE]            | [ALIAS_OR_VERSION]                  | [ROLE]                                                      |
| :-----: | :------------------- | :---------------------------------- | :---------------------------------------------------------- |
|  [01]   | `@typescript/native` | `npm:typescript@7.1.1-rc`           | Native Go `tsc` and LSP binary                              |
|  [02]   | `typescript`         | `npm:@typescript/typescript6@6.0.2` | JS compiler API for Nx and tools requiring `typescript`     |
|  [03]   | `@effect/tsgo`       | `0.76.0`                            | Effect LSP inlays, key checks, and Oxlint type-aware bridge |
|  [04]   | `tsrs`               | `7.1.0-beta.tsrs9`                  | Type-aware Oxlint backend patched by `@effect/tsgo`         |

Coupling and update constraints:
- `@typescript/native` and `tsrs` stay pinned to releases `@effect/tsgo` supports, and root `prepare` runs `effect-tsgo patch`
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service`, keeping LSP inlays while Oxlint owns Effect lints
- TypeScript 7 rejects removed options: `baseUrl`, `outFile`, `importsNotUsedAsValues`, `preserveValueImports`, `suppressImplicitAnyIndexErrors`
- `@rasm/conformance` rejects every removed option and redundant single-element `exclude: ["dist"]` on emitting project configs
- Default `target` in TypeScript 7 is `es2026`, while workspace configs set `target: "esnext"` and `lib: ["esnext"]` to match Node 27

## [02]-[PARALLEL_FLAGS]

Native Go compiler flags control parallel checking, project reference builds, and CPU or memory profiling:

| [INDEX] | [FLAG]                                     | [EFFECT]                                                        |
| :-----: | :----------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `--checkers <n>`                           | Sets parallel type-checker goroutines per project               |
|  [02]   | `--builders <n>`                           | Sets parallel project-reference build workers under `--build`   |
|  [03]   | `--stopBuildOnErrors`                      | Stops `--build` after the first project emitting errors         |
|  [04]   | `--pprofDir <dir>`                         | Writes Go `pprof` CPU and memory profiles for compiler analysis |
|  [05]   | `--disableDynamicImportExtensionRewriting` | Preserves `.ts` extensions in dynamic `import()` during emit    |

Flag behavior in workspace builds:
- `--checkers` defaults to 4 goroutines in multi-core runs; `--checkers 1` isolates nondeterministic cache contention during profiling
- `--builders` parallelizes independent subtrees of `tsconfig.json` project references during `tsc --build`
- `--pprofDir` outputs profiles inspectable with `go tool pprof` without recompiling `tsc`
- `--disableDynamicImportExtensionRewriting` preserves `.ts` dynamic `import()` specifiers when Node runs emitted files against source

## [03]-[PROGRAMMATIC_APIS]

`@typescript/native` replaces the monolithic `typescript` namespace with subpath exports backed by IPC to the Go binary or a WASI WebAssembly build:

| [INDEX] | [SUBPATH]                  | [EXPORTS]                                                                     |
| :-----: | :------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `@typescript/native/sync`  | Synchronous RPC client (`Snapshot`, `Program`, `Type`, `Symbol`, AST)         |
|  [02]   | `@typescript/native/async` | Asynchronous JSON-RPC client and transport for non-blocking tooling           |
|  [03]   | `@typescript/native/fs`    | Virtual file system callbacks passed across client snapshots                  |
|  [04]   | `@typescript/native/ast`   | AST nodes, `ast/is`, `ast/factory`, `ast/scanner`, `ast/visitor`, `ast/clone` |
|  [05]   | `@typescript/native/wasm`  | Experimental `wasip1/wasm` transport for browser and Worker hosts             |
|  [06]   | `@typescript/native/path`  | `RootedFilePath`, `RootedDirectoryPath`, URI conversions                      |
|  [07]   | `@typescript/native/proto` | Wire protocol types for custom transports                                     |

Content Mapper API (`schemas/contentmapper.schema.json`):
- JSON-RPC protocol mapping non-TS files (Markdown, SFCs, templates) to virtual TypeScript units inside the native compiler and LSP
- Defines four methods: `initialize` (negotiates `locale` and `positionEncodings`), `openProject`, `closeProject`, and `transform`
- `transform` returns mapped TypeScript text, source-position tables, and diagnostics without spawning a JS compiler plugin

## [04]-[LANGUAGE_AND_LIBS]

Language features and library partitions in TypeScript 7.1:
- Ambient import attributes type `with { type: 'json' }` and custom attributes (`ImportAttributes`) across static and dynamic imports
- Source phase imports (`import source mod from './file.wasm'`) type `WebAssembly.Module` bindings without instantiating module exports
- `erasableSyntaxOnly: true` forbids `enum`, runtime `namespace`, and parameter properties so Node 27 strips types unchanged
- `verbatimModuleSyntax: true` enforces explicit `import type` and implies `isolatedModules`
- `es2026` splits into `es2026.array`, `es2026.collection`, `es2026.error`, `es2026.iterator`, `es2026.json`, `es2026.math`, and `es2026.typedarrays`
- `lib: ["esnext"]` declares globals V8 15.6 lacks (`Iterator.prototype.chunks`, `Promise.allKeyed`, `Math.clamp`); probe Node before use

## [05]-[TYPE_CONSOLIDATION]

Derive types from existing declarations. Select runtime codecs and constructors for the behavior callers use:

| [INDEX] | [CONSTRUCT]             | [USE]                                                                             |
| :-----: | :---------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `Schema.Opaque<Self>()` | Named type for an existing schema, without changing its decoded values            |
|  [02]   | `Schema.Class<Self>`    | Domain records holding getters, methods, or `Equal`/`Hash` value semantics        |
|  [03]   | `VariantSchema`         | Multi-variant shapes (`select`, `insert`, `update`, `json`) from one table        |
|  [04]   | `Model.Class<Self>`     | SQL and JSON variant models built on `VariantSchema` (`effect/schema`)            |
|  [05]   | `Newtype.Newtype<K, A>` | Zero-overhead nominal scalar types with `makeIso`, `makeOrder`, `makeEquivalence` |
|  [06]   | `Data.TaggedEnum.Value` | Extracts one case of a `Data.TaggedEnum` without repeating field types            |

Type-checker performance and variance mechanics in TypeScript 7 (`relater.go`):
- `interface` declarations cache member tables by symbol identity in `relater.go`, avoiding structural re-expansion on wide intersections
- `type` aliases inline local shapes; Oxlint sets `consistent-type-definitions: "off"` and bans `Readonly<{ ... }>` wrappers
- Explicit variance annotations (`in`, `out`, `in out`) on generic types skip structural probing during assignability checks in `relater.go`
- `<const T>` type parameters infer readonly tuples and literal fields at call sites without caller `as const` assertions
- `NoInfer<T>` blocks an inference site from widening a type parameter constrained by a primary argument (`defaultValue: NoInfer<T>`)
- `as const satisfies Record<Union, Row>` proves exhaustiveness over a union while keeping literal keys and row types
- Method syntax inside a lookup table (`run(input: Case): Output`) enables bivariant per-case narrowing; `method-signature-style` stays `"off"`

## [06]-[DECORATORS_VERDICT]

TC39 Stage 3 decorators stay forbidden in Rasm source code:
- Node 27 (`v27.0.0-alpha.0.2.0`, V8 15.6) throws `SyntaxError: Invalid or unexpected token` on `@d class A {}` and omits `Symbol.metadata`
- Vite 8.4 / Rolldown / Oxc emits Stage 3 `@d class A {}` unlowered under default settings, crashing Node and browsers at parse time
- `tsc` under `target: "esnext"` leaves Stage 3 decorators unlowered; `experimentalDecorators` reverts to incompatible non-standard semantics
- Functional Effect replaces every decorator job: `Effect.fn` traces, `Context.Service` + `Layer` injects, `Schema` validates, `Match` dispatches
