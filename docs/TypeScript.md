# [TYPESCRIPT]

pnpm workspace layout, compiler configuration, Vitest suites, and package publishing for TypeScript projects Nx manages.

[GUIDES]:

| [INDEX] | [GUIDE]                            | [COVERS]                                                                         |
| :-----: | :--------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | [Compiler](typescript/Compiler.md) | Native `tsc` and `tsgo`, `tsconfig` layout, `@effect/tsgo`, variance, decorators |
|  [02]   | [Node](typescript/Node.md)         | Type stripping, `.node.ts` boundaries, built-ins, `Zip`, flags, `@types/node`    |
|  [03]   | [Quality](typescript/Quality.md)   | Lint configuration, custom rules, stylesheets, markup, bundles, package checks   |
|  [04]   | [Effect](typescript/Effect.md)     | Unstable and experimental modules of `effect` and `@effect/*`, usage rules       |
|  [05]   | [Naming](Naming.md)                | Identifier, file, and error naming rules enforced by Oxlint                      |

## [01]-[STANDARDS]

Workspace rules and root configuration:
- Packages join through folders matching `pnpm-workspace.yaml` `packages` globs and import siblings through `node_modules` links and `exports`
- `libs/typescript/web/` holds browser and web-server capabilities naming no vendor, one concept per folder named `@rasm/web-<concept>`
- Manifests specify versions only through `catalog:` and `workspace:` and hold no `scripts` or `project.json`
- Root `devDependencies` hold shared tools, workspace Nx plugins, and `types` packages root config files load
- Nix and the Windows SDK action pins pnpm. `pnpm-workspace.yaml` owns the workspace globs, catalog, and package manager settings
- Root `package.json` sets `"nx": { "includedScripts": [] }` so `prepare` never becomes an Nx target
- Root targets `check--typescript` (oxlint, `tsc`, knip), `check--jscpd`, and `check--conformance` (`nx conformance:check`) check workspace invariants
- Non-publishable emitting projects run oxlint under `check`; `noEmit` ones run `tsc` and oxlint; publishable ones split `check--{typescript,publint}`
- Hybrid emitting TS and Vite projects split `build` into `build--typescript` and `build--vite`; hybrid suites split `test--{vitest,playwright}`
- Upstream artifact aggregates (`build`, `codegen`, `typegen`) omit `params: 'forward'` so heterogeneous tools never leak CLI flags
- `nx.json` sets `useDaemonProcess: false` to avoid unrotated `daemon.log` growth, and the flake sets `NX_ISOLATE_PLUGINS=false` for faster graphs
- `storeDir` and `cacheDir` keep pnpm caches in `.cache/pnpm` on checkout volume for fast cloning and hard-linking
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
- Runtime imports go in `dependencies`, peers repeat in `devDependencies`, and `peerDependenciesMeta.<name>.optional` marks subpath peers
- `npm:` aliases install parallel versions (`@typescript/native`, `typescript`), and `link:` or `file:` stay in test fixtures

## [02]-[MANIFESTS]

Library `package.json` template:

```json
{
    "name": "@scope/<package>",
    "version": "0.1.0",
    "private": true,
    "description": "<what package is for>",
    "license": "MIT",
    "repository": { "type": "git", "url": "git+https://github.com/<owner>/<repository>.git", "directory": "<folder>" },
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "type": "module",
    "sideEffects": false,
    "imports": { "#/*": "./*.ts" },
    "exports": {
        "./<module>": "./<module>.ts",
        "./package.json": "./package.json"
    },
    "publishConfig": {
        "imports": { "#/*": "./dist/*.js" },
        "exports": {
            "./<module>": "./dist/<module>.js",
            "./package.json": "./package.json"
        },
        "access": "public"
    },
    "devDependencies": { "effect": "catalog:" },
    "peerDependencies": { "effect": "catalog:peers" }
}
```

Manifest fields:

| [INDEX] | [FIELD]         | [VALUE]                           | [REASON]                                             |
| :-----: | :-------------- | :-------------------------------- | :--------------------------------------------------- |
|  [01]   | `version`       | Package release version           | Release tooling reads and writes it in each manifest |
|  [02]   | `private`       | `true` where no upload is wanted  | Blocks `pnpm publish`                                |
|  [03]   | `description`   | Non-empty summary                 | No trailing period, article opener, or banned word   |
|  [04]   | `files`         | `dist` `.js` and `.d.ts` globs    | Tarball allowlist                                    |
|  [05]   | `type`          | `"module"`                        | Node treats `.js` as CommonJS without it             |
|  [06]   | `sideEffects`   | `false`, or files that register   | Bundlers drop unused modules                         |
|  [07]   | `imports`       | `#/*` and explicit asset patterns | Package files reach each other through `#/`          |
|  [08]   | `exports`       | Closed 1:1 entry per subpath      | Sorted alphabetically with `./package.json` last     |
|  [09]   | `publishConfig` | `imports` and `exports` to `dist` | Replaces source entries at pack                      |
|  [10]   | `nx`            | Facts no manifest row states      | Holds metadata and target options                    |

Exports and internal `#/` imports:
- `exports` point directly to `.ts` sources (`./a/b` -> `./a/b.ts` -> `./dist/a/b.js`) with zero remapped aliases
- Single-module libs and Nx plugins expose `.` (`./plugin.ts`), and conditional entries (`./server` `{ workerd, default }`) mirror `publishConfig`
- Manifests omit legacy `main`, `module`, and top-level `types`; `src/`, `internal/`, `index.ts`, and `.shared.ts` stay banned
- Multi-runtime suffixes (`.node.ts`, `.es5.ts`, `.worker.ts`) belong only in multi-runtime packages, exported 1:1 with suffix
- Internal imports use `#/<path>` (extensionless for `.ts`, explicit extension for `.json`/`.css`/`.svg`); unused `imports` keys fail knip
- `@rasm/vite/checks` resolves Vite-queried `#/` specifiers (`#/style.css?inline`), and oxlint enforces `#/` extensions over relative paths
- `sideEffects` names basenames (`host.*`) or asset globs (`./styles/*.css`) so one entry covers source and `dist`
- Test suites and apps omit `files` and `publishConfig`, while any sibling referenced via `workspace:` by a release package states a `version`

## [03]-[TSCONFIG]

Program layout rules:
- One tsconfig defines one program with one `types` list, `lib`, root folder, and emit decision; secondary configs exist only where those differ
- Shared options live in root `tsconfig.base.json` using `${configDir}` path templates; runtime bases live in `@rasm/uxp` and `@rasm/claude-harness`
- Type checking runs as an explicit Nx task because Vite, Vitest, and bundlers strip types unchecked

tsconfig layout:

| [INDEX] | [FILE]                    | [HOLDS]                                                                                         |
| :-----: | :------------------------ | :---------------------------------------------------------------------------------------------- |
|  [01]   | Root `tsconfig.base.json` | Shared compiler options (`"types": []`), no `include`, no `files`                               |
|  [02]   | Root `tsconfig.json`      | `extends` base, `"files": []`, `references` to workspace projects                               |
|  [03]   | Package `tsconfig.json`   | `extends` base, `references`, runtime `types` and `lib`                                         |
|  [04]   | Root `tsconfig.node.json` | `noEmit: true` over root configs, skill scripts, and derang fixtures                            |
|  [05]   | UXP `tsconfig.base.json`  | `extends` root base, UXP `lib`, `module: "preserve"`, `types` in `@rasm/uxp`                    |
|  [06]   | Hook `tsconfig.base.json` | `extends` root base, `module: "preserve"`, `.artifacts/claude-code` `files` in `claude-harness` |

Written compiler options and project references:

| [INDEX] | [OPTION]                             | [VALUE]                  | [REASON]                                                        |
| :-----: | :----------------------------------- | :----------------------- | :-------------------------------------------------------------- |
|  [01]   | `target` / `lib`                     | `esnext` / `["esnext"]`  | Matches Node ESM runtime and unlowered syntax                   |
|  [02]   | `module`                             | `nodenext` or `preserve` | `nodenext` for Node and libraries, `preserve` for bundled apps  |
|  [03]   | `outDir`                             | `${configDir}/dist`      | Emits into each package's `dist` (`.types` on multi-config app) |
|  [04]   | `composite`                          | `true`                   | Enables `declaration` and `incremental` for project references  |
|  [05]   | `emitDeclarationOnly`                | `true`                   | Referenced private packages emitting `.d.ts` without JS         |
|  [06]   | `noEmit`                             | `true`                   | Programs no other program references: suites, apps, tools       |
|  [07]   | `verbatimModuleSyntax`               | `true`                   | Enforces type-only imports and implies `isolatedModules`        |
|  [08]   | `erasableSyntaxOnly`                 | `true`                   | Refuses syntax Node type stripping rejects (`enum`, namespaces) |
|  [09]   | `exactOptionalPropertyTypes`         | `true`                   | Distinguishes absent keys from `undefined`                      |
|  [10]   | `noUncheckedIndexedAccess`           | `true`                   | Adds `undefined` to index reads                                 |
|  [11]   | `noPropertyAccessFromIndexSignature` | `true`                   | Requires bracket access on index signatures                     |
|  [12]   | `types`                              | Per program (`[]` base)  | Scopes ambient globals (`node`, `@cloudflare/workers-types`)    |

- Defaults stay omitted (`strict`, `moduleResolution`, `isolatedModules`, `esModuleInterop`, `moduleDetection`, `declarationMap`)
- `"composite": false` and `compilerOptions.paths` stay banned; UXP apps declare `./with-protocol` `types`
- ExtendScript programs use `lib: ["es5"]` over ES3 with `es5-shim` and `es5-sham`; Vite and swc targets derive from `UxpManifest.engine`
- Worker configs import constructors from `@cloudflare/config/public`. Run `nx typegen <project>` to write `.cloudflare/types/index.d.ts`
- Claude Code hook programs list generated `.artifacts/claude-code` declarations from `@rasm/claude-harness:typegen` in `files`
- Packages with `>= 1` concrete tsconfig include `@types/node` in `devDependencies` iff `'node'` is in `types` or `codegen` runs `node`/`tsdown`
- `@nx/js:typescript-sync` updates `references` on `nx sync` (`nx.json` `sync.applyChanges: true`); non-standard configs maintain own `references`
- Multi-program web apps (`products/web/portfolio`) use `"outDir": "${configDir}/.types"` so `.d.ts` and `.tsbuildinfo` skip Vite `dist/`

## [04]-[TESTING]

Vitest root layout and `@rasm/nx-vitest` inference:
- Root `vitest.config.ts` loads shared options (`vitestConfig.base`, `vitestConfig.bounded`) from pure-JS `@rasm/testing/vitest`
- `vitest.config.ts` sets `fsModuleCachePath: '.cache/vitest'` and `forceRerunTriggers: ['**/global-setup.ts']`
- Suites splitting into Vitest projects (Workers, container, or browser runs) keep a local `vitest.config.ts`, and root `vitest run` skips them
- Workspace packages with `vitest` in `devDependencies` (not `peerDependencies`) and no local `vitest.config.ts` run as inline projects
- Pure-Node inline projects use `pool: 'threads', isolate: false`; suites using `nx`, `@rasm/testing`, or `global-setup.ts` use `forks`
- `vitestConfig.bounded` adds `--process-timeout` and `--process-timeout-worker-stacks` on `pool === 'forks'` when inspector is off
- Root config sets `allowOnly: false`, `restoreMocks`, `restoreRandom`, `unstubEnvs`, `unstubGlobals`, and `.artifacts/vitest/attachments`
- Omitted inline `include` lets Vitest skip `*.test-d.ts` (type-checked by `tsc --noEmit`) while Knip still recognizes `*.test-d.ts` entries
- Hybrid Vitest and Playwright projects emit `test--vitest` and `test--playwright` behind an aggregate `test` target
- `@rasm/nx-vitest` infers `bench` (`cache: false`, `parallelism: false`, `--experimental.viteModuleRunner=false`) where `*.bench.ts` files match

## [05]-[PUBLISHING]

Build and check strategy by product kind:

| [INDEX] | [PRODUCT]              | [BUILD]                                 | [CHECK]                                  |
| :-----: | :--------------------- | :-------------------------------------- | :--------------------------------------- |
|  [01]   | Library                | `tsc`, one `.js` and `.d.ts` per source | `check--typescript` and `check--publint` |
|  [02]   | Private tool or script | None, Node strips types                 | `check` (`tsc --noEmit` + oxlint)        |
|  [03]   | Hybrid TS and Vite app | `build--typescript` and `build--vite`   | `check` (`tsc --noEmit` + oxlint)        |
|  [04]   | Pure Vite application  | `vite build`                            | `check` (`tsc --noEmit` + oxlint)        |

Emit, bundling, and pack checks:
- Libraries publish ES modules via `tsc` into `dist/`, preserving `#/` specifiers rewritten through `publishConfig.imports` and `exports`
- `files` allowlists `dist/**/*.js` and `dist/**/*.d.ts` so source maps, `.ts`, tests, and `*.tsbuildinfo` stay out of tarballs
- Apps and CLIs bundle with Vite (Rolldown and Oxc), listing `@rasm/vite/checks` first among their plugins
- Server and CLI bundles inline `devDependencies` (`noExternal: true`), disable mangling (`mangle: false`), and emit external source maps
- `@rasm/telemetry` reads external source maps lazily on first error, leaving `--enable-source-maps` off
- `@rasm/vite/single-executable` packs VFS archives via `effect/encoding` `Zip`, sets `NODE_COMPILE_CACHE`, and signs macOS binaries
- TS consumers referencing hybrid TS and Vite packages depend on `build--typescript`, leaving pure Vite outputs to `build--vite`
- `pack` (`pnpm pack --out <file>.tgz`) checks specifiers, `check--publint` runs `publint --strict`, and root `check--typescript` runs `knip`
- `release.version` sets `conventionalCommits: true`, `fallbackCurrentVersionResolver: "disk"`, `releaseBoundaryCheck: "error"`, `chore: publish`
- `nx-release-publish` runs `pnpm publish` on packed tarballs under GitHub Actions OIDC trusted publishing with automatic provenance
