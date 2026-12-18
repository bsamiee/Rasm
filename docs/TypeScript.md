# [TYPESCRIPT]

pnpm workspace layout, compiler configuration, Vitest suites, and package publishing for TypeScript projects Nx manages.

[GUIDES]:

| [INDEX] | [GUIDE]                            | [COVERS]                                                                         |
| :-----: | :--------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | [Compiler](typescript/Compiler.md) | Native `tsc` and `tsgo`, `tsconfig` layout, `@effect/tsgo`, variance, decorators |
|  [02]   | [Node](typescript/Node.md)         | Type stripping, `.node.ts` boundaries, built-ins, `Zip`, flags, `@types/node`    |
|  [03]   | [Effect](typescript/Effect.md)     | Unstable and experimental modules of `effect` and `@effect/*`, usage rules       |
|  [04]   | [Naming](Naming.md)                | Identifier, file, and error naming rules enforced by Oxlint                      |

## [01]-[STANDARDS]

Shared tools and package selection belong to the workspace root.
- Packages join through folders matching `pnpm-workspace.yaml` `packages` globs and import siblings through `node_modules` links and `exports`
- `libs/typescript/web/` holds browser and web-server capabilities naming no vendor, one concept per folder named `@rasm/web-<concept>`
- Declare imported or resolved dependencies in each member's `package.json`, including test tools
- Keep shared versions in `pnpm-workspace.yaml` and project targets under `nx` in `package.json`
- Root `devDependencies` hold shared tools, workspace Nx plugins, and `types` packages root config files load
- Root `package.json` sets `"nx": { "includedScripts": [] }` so `prepare` never becomes an Nx target
- Upstream artifact aggregates (`build`, `codegen`, `typegen`) omit `params: 'forward'` so heterogeneous tools never leak CLI flags

| [INDEX] | [SPECIFIER]       | [PUBLISHED_AS]        | [USE]                                                         |
| :-----: | :---------------- | :-------------------- | :------------------------------------------------------------ |
|  [01]   | `workspace:*`     | Exact sibling version | `dependencies` of packages released together, private members |
|  [02]   | `workspace:^`     | Caret range           | Sibling `peerDependencies`, consumers stay unpinned           |
|  [03]   | `catalog:`        | Catalog version       | Default for external dependencies                             |
|  [04]   | `catalog:peers`   | Catalog range         | Peer dependency on host packages (`effect`, frameworks)       |
|  [05]   | `catalog:workers` | Patch range           | Stable Vitest releases supported by the Cloudflare pool       |

- Default catalog entries pin versions. The `peers` catalog holds ranges. `catalogMode: strict` enforces catalog use on `pnpm add`
- Aliases replaced by a workspace package use `workspace:<package>@*` while keeping original import names
- `pnpm pack` and `pnpm publish` resolve catalog and workspace specifiers for consumers
- Runtime imports go in `dependencies`, and peers the package imports repeat in `devDependencies`
- Packages declare as peers the consumer packages their declarations or Nx targets need
- `peerDependenciesMeta.<name>.optional` marks subpath peers and tools a target probes for
- `npm:` installs the native and classic TypeScript compilers together. `infra` links generated Pulumi SDKs with `link:`

## [02]-[MANIFESTS]

Published libraries expose their source modules directly in the workspace.

```json
{
    "name": "@scope/<package>",
    "version": "0.1.0",
    "description": "<what the package provides>",
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "type": "module",
    "sideEffects": false,
    "imports": { "#/*": "./*.ts" },
    "exports": {
        "./<module>": "./<module>.ts",
        "./package.json": "./package.json"
    },
    "devDependencies": { "effect": "catalog:" },
    "peerDependencies": { "effect": "catalog:peers" }
}
```

- Release tooling owns `version`. Private projects set `private: true` and omit the release version and tarball allowlist
- Write a specific `description` without an opening article or trailing period
- Sort public subpaths with `./package.json` last. Nx and lint plugins expose their entry at `.`. Omit legacy `main`, `module` and top-level `types`
- Map each public module to its source with runtime suffixes (`.node.ts`, `.es5.ts`, `.worker.ts`) where applicable
- List specific export conditions such as `workerd` before `default`
- Add `imports` only for paths the package uses. Internal `#/` imports omit `.ts` and keep asset extensions (`.json`, `.css`, `.svg`)
- `@rasm/vite/checks` resolves queries such as `#/style.css?inline`. Oxlint enforces internal import spelling and Knip flags unused mappings
- Use `sideEffects: false` for pure modules. List registration files (`host.*`) and asset globs (`./styles/*.css`) when importing them has effects
- `os` limits a package to the systems it runs on
- Workspace packages depending on an `os`-limited package, development dependencies included, inherit its limit into `metadata.platforms`
- Keep `nx` for metadata and target options that Nx cannot infer

## [03]-[TSCONFIG]

Each program owns a file set, runtime globals and emit policy. Vite and Vitest strip types, so Nx runs type checking separately.

| [INDEX] | [FILE]                    | [ROLE]                                                                                        |
| :-----: | :------------------------ | :-------------------------------------------------------------------------------------------- |
|  [01]   | Root `tsconfig.base.json` | Shared compiler options with `${configDir}` paths and no input files or ambient types         |
|  [02]   | Root `tsconfig.json`      | Extends the base for Nx solution detection and references workspace projects with `files: []` |
|  [03]   | Root `tsconfig.node.json` | Checks root tooling, the pnpm hook and its JSON import, skill scripts and Derang fixtures     |
|  [04]   | Package program           | Extends the workspace base and selects runtime options, file boundaries and dependencies      |
|  [05]   | Package solution          | Extends the workspace base and lists child programs in `references` with `files: []`          |
|  [06]   | UXP `tsconfig.base.json`  | Self-contained published options for the UXP runtime, applied after the workspace base        |
|  [07]   | Hook `tsconfig.base.json` | Extends the workspace base and lists the declarations `@rasm/claude-harness:typegen` writes   |
|  [08]   | Test `tsconfig.base.json` | Extends the workspace base with `noEmit` and Node types for every suite and benchmark program |

- Use `tsconfig.json` for a package with one program, or as the solution for packages with per-runtime `tsconfig.<runtime>.json` programs
- Omit `include` when compiler discovery suffices. List runtime splits, generated declarations, and local JSON imported by composite programs
- For browser and Worker tests, match the Vitest glob recursively in both the runtime program's `include` and the Node program's `exclude`
- See [Compiler](typescript/Compiler.md) for the runtime base paths and project reference constraints

| [INDEX] | [OPTION]                             | [VALUE]                   | [REASON]                                                        |
| :-----: | :----------------------------------- | :------------------------ | :-------------------------------------------------------------- |
|  [01]   | `target` / `lib`                     | `esnext` / `["esnext"]`   | Matches Node ESM runtime and unlowered syntax                   |
|  [02]   | `module`                             | `nodenext` or `preserve`  | `nodenext` for Node and libraries, `preserve` for bundled apps  |
|  [03]   | `outDir`                             | `${configDir}/dist`       | Emits into each package's `dist` (`.types` on multi-config app) |
|  [04]   | `composite`                          | `true`                    | Enables `declaration` and `incremental` for project references  |
|  [05]   | `emitDeclarationOnly`                | `true`                    | Referenced private packages emitting `.d.ts` without JS         |
|  [06]   | `noEmit`                             | `true`                    | Programs no other program references: suites, apps, tools       |
|  [07]   | `verbatimModuleSyntax`               | `true`                    | Enforces type-only imports and implies `isolatedModules`        |
|  [08]   | `erasableSyntaxOnly`                 | `true`                    | Refuses syntax Node type stripping rejects (`enum`, namespaces) |
|  [09]   | `exactOptionalPropertyTypes`         | `true`                    | Distinguishes absent keys from `undefined`                      |
|  [10]   | `noUncheckedIndexedAccess`           | `true`                    | Adds `undefined` to index reads                                 |
|  [11]   | `noPropertyAccessFromIndexSignature` | `true`                    | Requires bracket access on index signatures                     |
|  [12]   | `types`                              | Per program, default `[]` | Scopes ambient globals (`node`, `@cloudflare/workers-types`)    |

- Defaults stay omitted (`strict`, `moduleResolution`, `isolatedModules`, `esModuleInterop`, `moduleDetection`, `declarationMap`)
- Keep `composite` enabled and resolve packages through their manifests. UXP apps inherit `@adobe-uxp-types/uxp/with-protocol` from the runtime base
- ExtendScript programs use `lib: ["es5"]` over ES3 with `es5-shim` and `es5-sham`; Vite and swc targets derive from `UxpManifest.engine`
- Worker configs import constructors from `@cloudflare/config/public`. Run `nx typegen <project>` to write `.cloudflare/types/index.d.ts`
- Claude Code hook programs list the `.artifacts/claude-code/@rasm/claude-harness` declarations of `@rasm/claude-harness:typegen` in `files`
- Declare `@types/node` in `devDependencies` when a program requests Node globals or code generation runs `node` or `tsdown`
- `nx sync` updates references through `@nx/js:typescript-sync`. Maintain `references` by hand in custom Node, browser, and Worker configs
- Web apps under `products/web` use `"outDir": "${configDir}/.types"` to keep declarations and build info outside Vite's `dist/`

## [04]-[TESTING]

`@rasm/testing/vitest` owns suite discovery and shared options. `@rasm/nx-vitest` infers Nx targets.
- Root `vitest.config.ts` discovers portable suites through `@rasm/testing/vitest` under `tests/{libs,products,tools,e2e}/`
- `tests/benchmarks/typescript/vitest.config.ts` finds benchmark packages through `@rasm/bench/vitest`, keeping names, roots, and Nx targets
- Suites with a local `vitest.config.ts` run separately from root discovery. Keep theme, Cloudflare and container setup local
- Nx loads Vitest beside each config, and a direct Workers run uses `pnpm --dir <suite> exec vitest run .workers.test.ts` to select the suite's runner
- `vitestConfig` takes a `packages` glob, or `browser` options, a `workers` plugin, and named `parts`, and prebundles Effect UI testing modules for Chromium
- Browser and Worker projects select `**/*.browser.test.ts` and `**/*.workers.test.ts` respectively
- Both configs select packages with a `vitest` development dependency and skip peers, fixtures, and packages with a local Vitest config
- Suites share unisolated `threads`, isolate them with an `nx` or `@nx/*` dependency, and use `forks` under `vitestIsolate` or `global-setup.ts`
- `nx.metadata.vitestLong`, a `global-setup.ts`, or an Nx package dependency selects long timeouts
- Forks outside benchmarks derive their process timeout from project `testTimeout` and `hookTimeout` while the inspector is off
- Shared defaults disallow `.only`, refuse snapshot writes, and restore mocks, stubs, and randomness
- Each suite writes attachments under `.artifacts/vitest/<package>/attachments`
- `--reporter=json` writes `output.json` under `.artifacts/vitest/<config owner>/`, and the shared benchmark run writes `bench.json` there
- Omitted inline `include` lets Vitest skip `*.test-d.ts` (type-checked by `tsc --noEmit`) while Knip still recognizes `*.test-d.ts` entries
- Hybrid Vitest and Playwright projects emit `test--vitest` and `test--playwright` behind an aggregate `test` target
- `playwrightConfig` of `@rasm/testing/playwright/config` retries no test and fails a run where a retried test passes
- `@rasm/nx-vitest` infers `bench` where `*.bench.ts` files match and runs benchmarks serially without task caching
- `@rasm/nx-typescript` infers `bench` on dependents of `benchHarness.package`, running `entry`
- `bench` holds one configuration per mode `entry` exports in `modes`, and `paired` takes `--base-ref`

## [05]-[PUBLISHING]

| [INDEX] | [PRODUCT]              | [BUILD]                                 | [CHECK]                                      |
| :-----: | :--------------------- | :-------------------------------------- | :------------------------------------------- |
|  [01]   | Library                | `tsc`, one `.js` and `.d.ts` per source | `check` (oxlint, `publint` when publishable) |
|  [02]   | Private tool or script | None, Node strips types                 | `check` (`tsc --noEmit` + oxlint)            |
|  [03]   | Hybrid TS and Vite app | `build--typescript` and `build--vite`   | `check` (oxlint)                             |
|  [04]   | Pure Vite application  | `vite build`                            | `check` (`tsc --noEmit` + oxlint)            |

- `tsc` emits library ES modules into `dist/`. The `files` allowlist includes JavaScript, declarations and any required assets, schemas or executables
- `.config/pnpmfile.mjs` rewrites `exports` and `imports` targets at pack time, including conditional targets (`./a/b.ts` to `./dist/a/b.js`)
- Declaration and asset paths stay intact
- Pack hook copies `license` and `repository` from the root manifest and derives `repository.directory` from the package path
- Taraz plugins derive rule links from their source repository fields
- `pnpm-workspace.yaml` sets public access. Keep `publishConfig` for package-specific behavior such as `executableFiles` on the Swift analyzer
- Import `defineConfig` from `vite` for inline configs and presets so TypeScript names `UserConfig` through the local package
- Place `@rasm/vite/checks` first in the plugin list
- `@rasm/vite/single-executable` sets `noExternal: true` and `mangle: false`
- VFS assets use `Zip`, and external source maps use `--enable-source-maps`
- Projects depending on a hybrid TS and Vite package depend on its `build--typescript` and on `build` of other emitting dependencies
