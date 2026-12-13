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

The workspace root owns shared tools and package selection.
- Packages join through folders matching `pnpm-workspace.yaml` `packages` globs and import siblings through `node_modules` links and `exports`
- `libs/typescript/web/` holds browser and web-server capabilities naming no vendor, one concept per folder named `@rasm/web-<concept>`
- Member packages declare the dependencies they import or resolve, including test tools. Keep shared version choices in `pnpm-workspace.yaml` and targets in `package.json` under `nx`
- Root `devDependencies` hold shared tools, workspace Nx plugins, and `types` packages root config files load
- Root `package.json` sets `"nx": { "includedScripts": [] }` so `prepare` never becomes an Nx target
- Upstream artifact aggregates (`build`, `codegen`, `typegen`) omit `params: 'forward'` so heterogeneous tools never leak CLI flags

| [INDEX] | [SPECIFIER]     | [PUBLISHED_AS]        | [USE]                                                         |
| :-----: | :-------------- | :-------------------- | :------------------------------------------------------------ |
|  [01]   | `workspace:*`   | Exact sibling version | `dependencies` of packages released together, private members |
|  [02]   | `workspace:^`   | Caret range           | Sibling `peerDependencies`, consumers stay unpinned           |
|  [03]   | `catalog:`      | Catalog version       | Every external dependency                                     |
|  [04]   | `catalog:peers` | Catalog range         | Peer dependency on host packages (`effect`, frameworks)       |

- The default catalog pins versions. The `peers` catalog holds ranges. `catalogMode: strict` enforces catalog use on `pnpm add`
- Aliases replaced by a workspace package use `workspace:<package>@*` while keeping original import names
- `pnpm pack` and `pnpm publish` resolve catalog and workspace specifiers for consumers
- Runtime imports go in `dependencies`, peers repeat in `devDependencies`, and `peerDependenciesMeta.<name>.optional` marks subpath peers
- `npm:` installs the native and classic TypeScript compilers together. `infra` links generated Pulumi SDKs with `link:`

## [02]-[MANIFESTS]

A published library exposes its source modules directly in the workspace.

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
- Map each public module to its source, preserving runtime suffixes (`.node.ts`, `.es5.ts`, `.worker.ts`) in multi-runtime packages. Conditional exports put specific runtimes such as `workerd` before `default`
- Add `imports` only for paths the package uses. Internal `#/` imports omit `.ts` and keep asset extensions (`.json`, `.css`, `.svg`)
- `@rasm/vite/checks` resolves queries such as `#/style.css?inline`. Oxlint enforces internal import spelling and Knip flags unused mappings
- Use `sideEffects: false` for pure modules. List registration files (`host.*`) and asset globs (`./styles/*.css`) when importing them has effects
- Keep `nx` for metadata and target options that Nx cannot infer

## [03]-[TSCONFIG]

Each program owns a file set, runtime globals and emit policy. Vite and Vitest strip types, so Nx runs type checking separately.

| [INDEX] | [FILE]                    | [ROLE]                                                                                      |
| :-----: | :------------------------ | :------------------------------------------------------------------------------------------ |
|  [01]   | Root `tsconfig.base.json` | Shared compiler options with `${configDir}` paths and no input files or ambient types        |
|  [02]   | Root `tsconfig.json`      | Extends the base for Nx solution detection and references workspace projects with `files: []` |
|  [03]   | Root `tsconfig.node.json` | Checks root tooling, the pnpm hook and its JSON import, skill scripts and Derang fixtures    |
|  [04]   | Package program           | Extends the workspace base and selects runtime options, file boundaries and dependencies     |
|  [05]   | Package solution          | Lists child programs in `references` with `files: []` and only `composite: true` in options   |
|  [06]   | UXP `tsconfig.base.json`  | Self-contained published options for the UXP runtime, applied after the workspace base       |
|  [07]   | Hook `tsconfig.base.json` | Extends the workspace base and includes generated declarations from `.artifacts/claude-code` |

- A single program uses `tsconfig.json`. A package with multiple programs uses that filename for its solution and `tsconfig.<runtime>.json` for each program
- Omit `include` when the compiler already selects the right files. Explicit lists cover runtime splits, generated declarations and imported local JSON in composite programs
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
- Claude Code hook programs list generated `.artifacts/claude-code` declarations from `@rasm/claude-harness:typegen` in `files`
- Declare `@types/node` in `devDependencies` when a program requests Node globals or code generation runs `node` or `tsdown`
- `nx sync` updates references through `@nx/js:typescript-sync`. Maintain references explicitly in custom configs such as `tsconfig.node.json`, `tsconfig.browser.json` and `tsconfig.worker.json`
- Web apps under `products/web` use `"outDir": "${configDir}/.types"` to keep declarations and build info outside Vite's `dist/`

## [04]-[TESTING]

`@rasm/testing/vitest` owns suite discovery and shared options. `@rasm/nx-vitest` infers Nx targets.
- Root `vitest.config.ts` discovers portable suites through `@rasm/testing/vitest` under `tests/{libs,products,tools,e2e}/`
- `tests/benchmarks/typescript/vitest.config.ts` discovers benchmark packages and preserves their names, roots, and Nx targets
- Suites with a local `vitest.config.ts` run separately from root discovery. Keep theme, Cloudflare and container setup local
- `withBrowser` prebundles the Effect UI testing modules for Chromium. Browser and Worker projects select `**/*.browser.test.ts` and `**/*.workers.test.ts` respectively
- Both configs select packages with a `vitest` development dependency and skip peers, fixtures, and packages with a local Vitest config
- Inline projects share `threads`, and `nx.metadata.vitestIsolate`, a `global-setup.ts`, or an `nx` or `@nx/devkit` dependency select isolated `forks`
- `nx.metadata.vitestLong`, a `global-setup.ts`, or a container, WebDriver, or MCP conformance dependency select `vitestConfig.long` timeouts
- Forks outside benchmarks have a process timeout while the inspector is off
- Shared defaults disallow `.only`, refuse snapshot writes, and restore mocks, stubs, and randomness
- Each suite writes attachments under `.artifacts/vitest/<package>/attachments`
- `--reporter=json` writes `output.json` under `.artifacts/vitest/<config owner>/`, and the shared benchmark run writes `bench.json` there
- Omitted inline `include` lets Vitest skip `*.test-d.ts` (type-checked by `tsc --noEmit`) while Knip still recognizes `*.test-d.ts` entries
- Hybrid Vitest and Playwright projects emit `test--vitest` and `test--playwright` behind an aggregate `test` target
- `@rasm/nx-vitest` infers `bench` where `*.bench.ts` files match and runs benchmarks serially without task caching

## [05]-[PUBLISHING]

| [INDEX] | [PRODUCT]              | [BUILD]                                 | [CHECK]                                      |
| :-----: | :--------------------- | :-------------------------------------- | :------------------------------------------- |
|  [01]   | Library                | `tsc`, one `.js` and `.d.ts` per source | `check` (oxlint, `publint` when publishable) |
|  [02]   | Private tool or script | None, Node strips types                 | `check` (`tsc --noEmit` + oxlint)            |
|  [03]   | Hybrid TS and Vite app | `build--typescript` and `build--vite`   | `check` (oxlint)                             |
|  [04]   | Pure Vite application  | `vite build`                            | `check` (`tsc --noEmit` + oxlint)            |

- `tsc` emits library ES modules into `dist/`. The `files` allowlist includes JavaScript, declarations and any required assets, schemas or executables
- `.config/pnpmfile.mjs` rewrites TypeScript targets in `exports` and `imports` at pack time, including conditional entries. For example, `./a/b.ts` becomes `./dist/a/b.js`. Declaration and asset paths stay intact
- The same hook copies `license` and `repository` from the root manifest and derives `repository.directory` from the package path. Taraz plugins also read their source repository fields to build rule links
- `pnpm-workspace.yaml` sets public access. Keep `publishConfig` for package-specific behavior such as `executableFiles` on the Swift analyzer
- Use `defineConfig` from `vite` for inline configs and preset calls. The local import lets TypeScript name the exported `UserConfig` without a path into another package's `node_modules`
- Place `@rasm/vite/checks` first in the plugin list
- `@rasm/vite/single-executable` bundles dependencies with `noExternal: true`, keeps names with `mangle: false`, packs VFS assets with `Zip` and enables external source maps with `--enable-source-maps`
- Projects depending on a hybrid TS and Vite package depend on its `build--typescript` and on `build` of other emitting dependencies
