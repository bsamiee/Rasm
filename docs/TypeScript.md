# [TYPESCRIPT]

pnpm workspace layout, compiler configuration, Vitest suites, and package publishing for TypeScript projects Nx manages.

[GUIDES]:

| [INDEX] | [GUIDE]                                  | [COVERS]                                                                     |
| :-----: | :--------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | [TypeScript7](typescript/TypeScript7.md) | TS 7.1 native Go compiler, `@effect/tsgo` coupling, APIs, types, decorators  |
|  [02]   | [Effect](typescript/Effect.md)           | Effect 4.2.1 core modules, STM, schema compilers, optics, patches            |
|  [03]   | [Node27](typescript/Node27.md)           | Node 27 runtime, V8 15.6 boundaries, built-ins, flags, `@types/node` patch   |
|  [04]   | [Quality](typescript/Quality.md)         | Oxlint, `rasm/*` rules, ast-grep, Stylelint 18.2, Vite 8, HTML/axe, DevTools |
|  [05]   | `docs/typescript/effect/`                | Per-family guides: `ui`, `ui-kit`, `chat`, `http`, `rpc`, `sql`, `ai`, more  |

## [01]-[WORKSPACE]

Workspace rules and root configuration:
- Packages join through folders matching `pnpm-workspace.yaml` `packages` globs and import siblings through `node_modules` links and `exports`
- Manifests specify versions only through `catalog:` and `workspace:` and hold no task scripts or `project.json`
- Root `devDependencies` hold shared tools, workspace Nx plugins, and `types` packages root config files load
- Root `package.json` omits `packageManager`, `workspaces`, and `pnpm` fields because mise pins pnpm and `pnpm-workspace.yaml` owns settings
- Root `package.json` sets `"nx": { "includedScripts": [] }` so `prepare` never becomes an Nx target
- Root targets `check--typescript` (oxlint, `tsc`, knip) and `check--jscpd` check root files and workspace-wide invariants
- Each project with a `tsconfig.json` runs type-aware oxlint, `tsc`, `publint`, and `attw` under `check`, and applies oxlint fixes under `fix`
- `nx.json` sets `useDaemonProcess: false` to avoid unrotated `daemon.log` growth, and mise sets `NX_ISOLATE_PLUGINS=false` for faster graphs
- `virtualStoreType` stays `project` so `effect-tsgo patch` can patch files under `node_modules`
- `storeDir` and `cacheDir` keep pnpm caches in `.cache/pnpm` on the checkout volume for fast cloning and hard-linking
- `minimumReleaseAge: 0` installs releases immediately, `saveExact: true` writes exact versions, and `allowBuilds` approves install scripts

Catalog and dependency specifiers:

| [INDEX] | [SPECIFIER]     | [PUBLISHED_AS]        | [USE]                                                         |
| :-----: | :-------------- | :-------------------- | :------------------------------------------------------------ |
|  [01]   | `workspace:*`   | Exact sibling version | `dependencies` of packages released together, private members |
|  [02]   | `workspace:^`   | Caret range           | Sibling `peerDependencies`, consumers stay unpinned           |
|  [03]   | `catalog:`      | Catalog version       | Every external dependency                                     |
|  [04]   | `catalog:peers` | Catalog range         | Peer dependency on host packages (`effect`, frameworks)       |

- Default `catalog` holds exact versions and named `peers` holds peer ranges; `catalogMode: strict` enforces catalog usage on `pnpm add`
- Aliases replaced by a workspace package use `workspace:<package>@*` while keeping original import names
- `pnpm pack` and `pnpm publish` resolve every `catalog:` entry so committed manifests hold no literal version
- Runtime imports go in `dependencies`, peers repeat in `devDependencies`, and `peerDependenciesMeta.<name>.optional` marks subpath-only peers
- `npm:` aliases install one package at parallel versions (TypeScript 6 and 7), and `link:` or `file:` specifiers stay in test fixtures

## [02]-[MANIFESTS]

Library `package.json` template:

```json
{
    "name": "@scope/<package>",
    "version": "0.1.0",
    "private": true,
    "description": "<what the package is for>",
    "license": "MIT",
    "repository": { "type": "git", "url": "git+https://github.com/<owner>/<repository>.git", "directory": "<folder>" },
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "type": "module",
    "sideEffects": false,
    "imports": { "#/*": "./*.ts" },
    "exports": {
        "./<module>": "./<module>.ts",
        "./node": "./node.ts",
        "./package.json": "./package.json"
    },
    "publishConfig": {
        "imports": { "#/*": "./dist/*.js" },
        "exports": {
            "./<module>": "./dist/<module>.js",
            "./node": "./dist/node.js",
            "./package.json": "./package.json"
        },
        "access": "public"
    },
    "devDependencies": { "effect": "catalog:" },
    "peerDependencies": { "effect": "catalog:peers" },
    "engines": { "node": ">=27.0.0-0" }
}
```

Manifest fields:

| [INDEX] | [FIELD]         | [VALUE]                           | [REASON]                                             |
| :-----: | :-------------- | :-------------------------------- | :--------------------------------------------------- |
|  [01]   | `version`       | Package release version           | Release tooling reads and writes it in each manifest |
|  [02]   | `private`       | `true` where no upload is wanted  | Blocks `pnpm publish` alone                          |
|  [03]   | `files`         | `dist` `.js` and `.d.ts` globs    | Tarball allowlist                                    |
|  [04]   | `type`          | `"module"`                        | Node treats `.js` as CommonJS without it             |
|  [05]   | `sideEffects`   | `false`, or files that register   | Bundlers drop unused modules                         |
|  [06]   | `imports`       | Rows its specifiers use           | Package files reach each other through `#/`          |
|  [07]   | `exports`       | One entry per public module       | Closed entry map blocking unlisted paths             |
|  [08]   | `publishConfig` | `imports` and `exports` to `dist` | Replaces source entries at pack                      |
|  [09]   | `engines.node`  | `>=27.0.0-0`                      | Matches pinned Node 27 alpha mise installs           |
|  [10]   | `nx`            | Facts no manifest row states      | Holds metadata and target options                    |

Exports and internal `#/` imports:
- `exports` point to source files so Node type-stripping, TypeScript, and Vite resolve sibling source directly without a prior build
- Manifests omit legacy `main`, `module`, and top-level `types`
- Each public module exposes one named subpath (`./contract`, `./arabic/joining`); `.` serves single-module packages, and `index.ts` is forbidden
- `"./package.json"` stays exported for manifest readers, conditional entries order `types` first and `default` last, and `null` blocks wildcards
- Plain string targets need no `types` condition because TypeScript locates `.d.ts` beside `.js`
- Internal imports use `#/<path>` (extensionless for `.ts`, explicit extension for assets); unused `imports` keys fail knip
- `@rasm/vite/checks` resolves Vite-queried `#/` specifiers (`#/toast.css?inline`), and oxlint enforces `#/` extensions while refusing relative paths
- `sideEffects` names basenames (`panel.*`) so one entry covers source and `dist`
- Test suites and apps omit `files` and `publishConfig`, while any sibling referenced via `workspace:` by a release package states a `version`

## [03]-[TSCONFIG]

Program layout rules:
- One tsconfig defines one program with one `types` list, `lib`, root folder, and `noEmit` decision; secondary configs exist only where those differ
- Shared options live in root `tsconfig.base.json` using `${configDir}` path templates; runtime bases live in `@rasm/uxp` and `@rasm/claude-code`
- Type checking runs as an explicit Nx task because Vite, Vitest, and bundlers strip types unchecked

tsconfig layout:

| [INDEX] | [FILE]                    | [HOLDS]                                                                                               |
| :-----: | :------------------------ | :---------------------------------------------------------------------------------------------------- |
|  [01]   | Root `tsconfig.base.json` | Every shared compiler option, no `include`, no `files`                                                |
|  [02]   | Root `tsconfig.json`      | `extends` base, `"include": []`, `references` to each project                                         |
|  [03]   | Package `tsconfig.json`   | `extends` base, `references`, runtime `types` and `lib`                                               |
|  [04]   | Root `tsconfig.node.json` | `noEmit: true` over root `vitest.config.ts` and `.config/stylelint.config.ts`, `references` support   |
|  [05]   | UXP `tsconfig.base.json`  | `extends` root base, UXP `lib`, `module`, and `types`, in `@rasm/uxp`                                 |
|  [06]   | Hook `tsconfig.base.json` | `extends` root base, `module`, and Claude Code engine declarations in `files`, in `@rasm/claude-code` |

Written compiler options:

| [INDEX] | [OPTION]                             | [VALUE]                  | [REASON]                                                        |
| :-----: | :----------------------------------- | :----------------------- | :-------------------------------------------------------------- |
|  [01]   | `target`                             | `esnext`                 | Node matches `engines.node` and runs emitted syntax unlowered   |
|  [02]   | `lib`                                | `["esnext"]`             | Matches `target`                                                |
|  [03]   | `module`                             | `nodenext`               | Node code and published libraries, resolution following it      |
|  [04]   | `module`                             | `preserve`               | Bundled apps and declarations `nodenext` misreads               |
|  [05]   | `outDir`                             | `${configDir}/dist`      | Emits into each package's `dist`                                |
|  [06]   | `composite`                          | `true`                   | Enables `declaration` and `incremental` for references          |
|  [07]   | `sourceMap`                          | `true` where `tsc` emits | Maps stack traces to source lines                               |
|  [08]   | `verbatimModuleSyntax`               | `true`                   | Enforces type-only imports and implies `isolatedModules`        |
|  [09]   | `erasableSyntaxOnly`                 | `true`                   | Refuses syntax Node type stripping rejects (`enum`, namespaces) |
|  [10]   | `exactOptionalPropertyTypes`         | `true`                   | Distinguishes absent keys from `undefined`                      |
|  [11]   | `noUncheckedIndexedAccess`           | `true`                   | Adds `undefined` to index reads                                 |
|  [12]   | `noPropertyAccessFromIndexSignature` | `true`                   | Requires bracket access on index signatures                     |
|  [13]   | `skipLibCheck`                       | `true`                   | Leaves dependency declarations to their own builds              |
|  [14]   | `types`                              | Per program              | Default `[]` loads no ambient globals                           |
|  [15]   | `plugins`                            | Effect language service  | Provides LSP inlays and key checks (`diagnostics: false`)       |
|  [16]   | `noEmit`                             | `true`                   | Programs no other program references: suites, apps, tools       |

- Unwritten defaults stay omitted: `strict`, `moduleResolution`, `rootDir`, `isolatedModules`, `esModuleInterop`, `moduleDetection`, `declarationMap`
- Runtime globals stay scoped: Node `["node"]`, Workers `["@cloudflare/workers-types"]`, browsers `["vite/client"]` with DOM `lib`; pure libs set none
- Workerd suites pair `tsconfig.node.json` with `tsconfig.worker.json` over `*.workers.test.ts`
- UXP programs use `es2023`, `dom`, `es2024` minus `es2024.promise`, `types` `["node", "@adobe-uxp-types/uxp/with-protocol"]`, and `adobe:<app>` paths
- UXP macro imports reference `tsconfig.node.json`, and files shared across Node and UXP use `.shared.ts` and `tsconfig.shared.json`
- ExtendScript programs use `lib: ["es5"]` over ES3 with `es5-shim` and `es5-sham`; Vite and swc targets derive from `UxpManifest.engine`
- Claude Code hook programs list generated `.artifacts/claude-code` declarations from `@rasm/claude-code:typegen` in `files`
- CI excludes projects carrying or depending on `claude-code` host or technology metadata because runners lack local declarations
- `@rasm/nx-typescript` infers `build` for emitting programs and `check` for `noEmit` programs
- Multi-program packages run `tsc` in declared order so concurrent reference builds never truncate shared `.d.ts` files

## [04]-[PROJECT_REFERENCES]

Project references and sync generation:
- `references` let `tsc -b` load emitted `.d.ts` from workspace packages instead of re-checking sibling source under mismatched `lib` or `types`
- Referenced projects set `composite: true`, and solution configs with `"files": []` can reference `noEmit` programs without hitting TS6310
- `@rasm/nx-typescript` runs `tsc --build` when a config sets `references` and `tsc` otherwise; root `check--typescript` checks `tsconfig.node.json`
- `@nx/js` `typescript-sync` updates `references` on `nx sync`, writing `tsconfig.lib.json` or `tsconfig.app.json`, else `tsconfig.json`
- Runtime configs use `nx.sync.ignoredDependencies` to skip dependencies used only by sibling programs or `noEmit` projects
- Non-standard configs (`node`, `extendscript`, `shared`, `worker`, `server`) maintain their own `references`

## [05]-[COMPILERS]

TypeScript 7 native compiler alongside TypeScript 6 JS API:
- `@typescript/native` supplies binary `tsc` (`7.1.1-rc`), rejecting every option TypeScript 6 deprecated
- `typescript` aliases TypeScript 6 (`6.0.2`) for Nx core and tools requiring the JS compiler API
- Root `prepare` runs `effect-tsgo patch` against `@typescript/native`, `tsrs`, and `oxlint`
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` handles LSP inlays while Oxlint enforces Effect lints
- Use [TypeScript7](typescript/TypeScript7.md) for parallel flags, programmatic APIs, and types, and [Quality](typescript/Quality.md) for linting

## [06]-[TESTING]

Vitest root layout and `@rasm/nx-vitest` inference:
- Vitest loads config from workspace root or `--config`; inline projects in `test.projects` inherit root options (`extends: true`)
- Root-only options (`reporters`, `passWithNoTests`, `silent`, `attachmentsDir`) apply at root alone
- Inline projects setting `root`, `alias`, `plugins`, or `resolve` start their own Vite server; `--project <name>` filters with `*` and `!`
- `@rasm/nx-vitest` reads resolved root `vitest.config.ts` and infers `test` per Nx project holding an inline project's `root`
- `@rasm/nx-vitest` infers `bench` (`cache: false`, `parallelism: false`) where matching `*.bench.*` files exist
- Browser-enabled suites carry provider technology (`playwright`) in `metadata.technologies`, run unbatched, and route to CI job `Browser`
- Non-browser suites sharing config and options batch into one `vitest run` invocation with one worker pool
- Inferred targets hash loaded config files and out-of-root test directories; edits to shared root options invalidate every suite cache

Root `vitest.config.ts` conventions and resolution:
- Workspace packages with `vitest` in `devDependencies` (not `peerDependencies`) become inline projects named after manifest `name`
- `@cloudflare/vitest-plugin` suites split into `<name> workers` (`*.workers.test.ts`) and `<name> node`
- `@vitest/browser-playwright` suites run headless Chromium in browser mode
- Suites depending on `nx` or `@nx/devkit` disable the Nx daemon and isolate `.nx/workspace-data`
- Root config enables `allowOnly: false`, `unstubEnvs: true`, `unstubGlobals: true`, `restoreMocks: true`, and `experimental.traceTimeline: true`
- Node suites pass `--disable-warning=ExperimentalWarning`, `--process-timeout` (twice `testTimeout`), and `--process-timeout-worker-stacks`
- Attachments write under each target's `outputPath` inside `.artifacts/vitest/<project>/`
- Vite reads tsconfig `paths` only with `resolve.tsconfigPaths: true` (Node never reads them), and `require()` bypasses Vite transforms
- `ssr.resolve.conditions` configures Node module resolution, and `resolve.conditions` configures browser mode

## [07]-[PUBLISHING]

Build and check strategy by product kind:

| [INDEX] | [PRODUCT]               | [BUILD]                                 | [CHECK]                  |
| :-----: | :---------------------- | :-------------------------------------- | :----------------------- |
|  [01]   | Library                 | `tsc`, one `.js` and `.d.ts` per source | `tsc`, `publint`, `attw` |
|  [02]   | Private tool or script  | None, Node strips types                 | `tsc --noEmit`           |
|  [03]   | CLI or server, one file | `vite build`, server environment        | `tsc --noEmit`           |
|  [04]   | Browser application     | `vite build`                            | `tsc --noEmit`           |

Emit, bundling, and single executables:
- Libraries publish ES modules alone via `tsc` into `dist/`, preserving `#/` specifiers rewritten through `publishConfig.imports` and `exports`
- `files` allowlists `dist/**/*.js` and `dist/**/*.d.ts` so source maps, `.ts`, tests, and `*.tsbuildinfo` stay out of tarballs
- Apps and CLIs bundle with Vite 8 (Rolldown and Oxc); `@rasm/vite/checks` refuses broken warnings, local cycles, and `hidden` sourcemaps
- Server and CLI bundles inline `devDependencies` (`noExternal: true`), disable mangling (`mangle: false`), and emit external source maps
- `@rasm/telemetry` reads external source maps lazily on first error, leaving `--enable-source-maps` off
- `@rasm/vite/single-executable` enables Node compile caches under `NODE_COMPILE_CACHE` and runs `strip -x` on macOS before `codesign`
- Targets reading sibling `dist/` depend on `^build`

Pack checks, versioning, and npm publishing:

| [INDEX] | [TARGET]            | [COMMAND]                    | [FINDS]                                                        |
| :-----: | :------------------ | :--------------------------- | :------------------------------------------------------------- |
|  [01]   | `pack`              | `pnpm pack --out <file>.tgz` | `workspace:` sibling missing `version`, unresolved `catalog:`  |
|  [02]   | `check`             | `publint --strict`, `attw`   | Missing tarball `exports`/`imports`/`bin` and broken ESM types |
|  [03]   | `check--typescript` | `knip`                       | Undeclared imports and unused manifest entries                 |

- `release.version.preserveLocalDependencyProtocols` keeps committed `workspace:` references untouched
- `nx-release-publish` runs `pnpm publish` on packed tarballs under GitHub Actions OIDC trusted publishing with automatic provenance
- First publishes of a new npm package run manually with `NODE_AUTH_TOKEN`, then register trusted publishing via `npm trust github`
- New npm trusted publishers expire after 2 days without a publish, `@rasm` requires org membership, and releases publish in dependency order
