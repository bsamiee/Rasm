# [TYPESCRIPT]

pnpm workspace layout, compiler configuration, Vitest suites, and package publishing for TypeScript projects Nx manages.

[GUIDES]:

| [INDEX] | [GUIDE]                               | [COVERS]                                                                        |
| :-----: | :------------------------------------ | :------------------------------------------------------------------------------ |
|  [01]   | [Compiler](typescript/Compiler.md)    | Native `tsc` and `tsgo`, `@effect/tsgo`, flags, checker cost, decorators        |
|  [02]   | [Node](typescript/Node.md)            | Type stripping, `.node.ts` boundaries, built-ins, `Zip`, flags, `@types/node`   |
|  [03]   | [Effect](typescript/Effect.md)        | Unstable and experimental modules of `effect` and `@effect/*`, usage rules      |
|  [04]   | [Reference](typescript/TypeScript.md) | Inference, codecs, Effect graphs, declaration emit, package resolution, runtime |
|  [05]   | [Naming](Naming.md)                   | Identifier, file, and error naming rules enforced by Oxlint                     |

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
- Packages inherit the `os` limits of workspace `dependencies` and `devDependencies` into `metadata.platforms`
- Optional workspace dependencies pass on their limit when both packages hold a `tsconfig.json`
- Keep `nx` for metadata and target options that Nx cannot infer

## [03]-[TSCONFIG]

Each program owns a file set, runtime globals and emit policy. Vite and Vitest strip types, so Nx runs type checking separately.

| [INDEX] | [FILE]                         | [ROLE]                                                                                        |
| :-----: | :----------------------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | Root `tsconfig.base.json`      | Shared compiler options with `${configDir}` paths and no input files or ambient types         |
|  [02]   | `.config/tsconfig.effect.json` | Effect language service options the base extends, kept from the key of every task             |
|  [03]   | Root `tsconfig.json`           | Extends the base for Nx solution detection and references workspace projects with `files: []` |
|  [04]   | Root `tsconfig.node.json`      | Checks root tooling, the pnpm hook and its JSON import, skill scripts and Derang fixtures     |
|  [05]   | Package program                | Extends the workspace base and selects runtime options, file boundaries and dependencies      |
|  [06]   | Package solution               | Extends the workspace base and lists child programs in `references` with `files: []`          |
|  [07]   | `@rasm/uxp/tsconfig.base.json` | Published options for the UXP runtime, extended after the workspace base                      |
|  [08]   | Hook `tsconfig.base.json`      | Extends the workspace base and lists the declarations `@rasm/claude-harness:typegen` writes   |
|  [09]   | Test `tsconfig.base.json`      | Extends the workspace base with `noEmit` and Node types for every suite and benchmark program |

- Use `tsconfig.json` for a package with one program, or as the solution for packages with per-runtime `tsconfig.<runtime>.json` programs
- Package solutions extend the base, as referenced projects need its `composite` (TS6306)
- Published `tsconfig` files extend nothing outside their tarball
- Omit `include` when compiler discovery suffices. List runtime splits, generated declarations, and local JSON imported by composite programs
- For browser and Worker tests, match the Vitest glob recursively in both the runtime program's `include` and the Node program's `exclude`
- Emitting programs list `dist` in an explicit `exclude`, as one replaces the compiler's defaults, `outDir` included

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
- Claude Code hook programs extend the harness base by relative path, which Rolldown and Vitest resolve
- Hook programs list the `.artifacts/claude-code/@rasm/claude-harness` declarations of `@rasm/claude-harness:typegen` in `files`
- Declare `@types/node` in `devDependencies` when a program requests Node globals or code generation runs `node` or `tsdown`
- `nx sync` writes the references of `tsconfig.json` and each runtime config listed under `runtimeTsConfigFileNames` in `nx.json`
- Generator programs set `composite: false` with `noEmit`, as no program can reference them (TS6310)
- Web apps under `products/web` use `"outDir": "${configDir}/.types"` to keep declarations outside Vite's `dist/`

## [04]-[TESTING]

`@rasm/testing/vitest` declares projects, and `@rasm/nx-vitest` infers targets from Vitest's resolved config.
- Root `vitest.config.ts` discovers packages with `*.test.ts` under `tests/{libs,products,tools,e2e}/`, and Vitest selects tests within each package
- `tests/benchmarks/typescript/vitest.config.ts` discovers packages with `*.bench.ts`
- Package manifests supply project names, and local Vitest or Vite configs own their suites
- Shared Node projects load existing `global-setup.ts` and `setup.ts`, and Vitest's isolated forks provide process isolation
- Browser and Worker projects select `*.browser.test.ts` and `*.workers.test.ts`. Nx loads Vitest beside each config
- Shared settings restrict snapshot writes and restore mocks, stubs, and randomness. Integration suites own exceptions to the default timeout
- Direct Vitest runs write attachments under `.artifacts/vitest/<config owner>/`. Nx assigns attachments per project
- `tsc --noEmit` checks `*.test-d.ts` files
- Hybrid Vitest and Playwright projects run both under `test`, one alone with `-c vitest` or `-c playwright`
- `playwrightConfig` of `@rasm/testing/playwright/config` retries no test and fails a run where a retried test passes
- `@rasm/nx-vitest` infers `bench` where `*.bench.ts` files match and runs benchmarks serially without task caching
- `@rasm/nx-typescript` infers `bench` on dependents of `benchHarness.package`, running `entry`
- `bench` holds one configuration per mode `entry` exports in `modes` and compares with the merge base by default

## [05]-[PUBLISHING]

| [INDEX] | [PRODUCT]              | [BUILD]                                 | [CHECK]                                      |
| :-----: | :--------------------- | :-------------------------------------- | :------------------------------------------- |
|  [01]   | Library                | `tsc`, one `.js` and `.d.ts` per source | `check` (oxlint, `publint` when publishable) |
|  [02]   | Private tool or script | None, Node strips types                 | `check` (`tsc --noEmit` + oxlint)            |
|  [03]   | Hybrid TS and Vite app | `build--typescript` beside `vite build` | `check` (oxlint)                             |
|  [04]   | Pure Vite application  | `vite build`                            | `check` (`tsc --noEmit` + oxlint)            |

- Type checks depend on `build` of referenced projects
- Build information sits under `$CACHE_DIR/tsc/` at the path of its config, and a cache hit restores it with the files it describes
- Vite plugins stating `api.nx.mode` add a `build--<mode>` target, so `build` writes the Cloudflare Worker and `build--node` the Node server
- `tsc` emits library ES modules into `dist/`. The `files` allowlist includes JavaScript, declarations and any required assets, schemas or executables
- `.config/pnpmfile.mjs` rewrites `exports` and `imports` targets at pack time, including conditional targets (`./a/b.ts` to `./dist/a/b.js`)
- Declaration and asset paths stay intact
- `pack` writes one `<name>.tgz`, restored while its files and published manifest stay the same. `publint` and releases alone depend on it
- `assets` in `pack` options archives folders outside the package (`{ "include": "<workspace folder>" }`)
- Pack hook copies `license` and `repository` from the root manifest and derives `repository.directory` from the package path
- Taraz plugins derive rule links from their source repository fields
- `pnpm-workspace.yaml` sets public access. Keep `publishConfig` for package-specific behavior such as `executableFiles` on the Swift analyzer
- Import `defineConfig` from `vite` for inline configs and presets so TypeScript names `UserConfig` through the local package
- Place `@rasm/vite/checks` first in the plugin list
- `@rasm/vite/single-executable` sets `noExternal: true` and `mangle: false`
- VFS assets use `Zip`, and external source maps use `--enable-source-maps`
