# [NODE_PACKAGES_AND_BUILD]

Packages run from source in the workspace and from compiled files once published.

## [01]-[MANIFESTS]

`exports` and `imports` point at `.ts` source, so Node, `tsc`, and Vite resolve sibling packages without a build:
- Importers name a module (`@scope/catalog/document`), as a package without a `.` entry evaluates only what it uses
- `"#/*"` in `imports` resolves files of the package itself
- `exports` is a closed one-to-one map of public modules, and no internal folder exists to close
- `pnpmfile`’s `beforePacking` hook rewrites each `.ts` leaf to `./dist/*.js` and sets `repository` from git `origin` and `license` during packing
- `access` and `gitChecks` sit in `pnpm-workspace.yaml`, and trusted publishing (`id-token: write`) attaches provenance
- Packages an exported declaration names are `dependencies` or peers, `@types/*` included, as consumers resolve them from the `.d.ts`
- Inferred export types can name a package no source imports, which fails with `TS2883` until the manifest lists it or the export states its type
- Packages limited by `os` go in `optionalDependencies` of a portable package, as npm fails elsewhere (`EBADPLATFORM`), and load on that system alone
- Declare a peer when the host supplies the dependency, including in private packages. Put tools used only during development in `devDependencies`

```json
{
    "name": "@scope/catalog",
    "version": "0.1.0",
    "type": "module",
    "sideEffects": false,
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "imports": {
        "#/*": "./*.ts"
    },
    "exports": {
        "./document": "./document.ts",
        "./document.node": "./document.node.ts",
        "./package.json": "./package.json"
    }
}
```

## [02]-[TSCONFIG]

One root `tsconfig.base.json` holds every shared option, and each program extends it with its runtime `types`, `lib`, emit decision, and `references`:

```json
{
    "extends": "../../tsconfig.base.json",
    "exclude": ["dist", "**/*.node.ts"],
    "references": [{ "path": "../core" }]
}
```

- Programs omit `include` where tsc's default file set holds
- Second programs exist where `types`, `lib`, or emit differ: `tsconfig.lib.json` excludes `**/*.node.ts`, `tsconfig.node.json` sets `types: ["node"]`
- Packages compiled by one program with `types: ["node"]` run on Node alone and take no `.node.ts` suffix
- `extends` arrays add only a multi-option runtime layer a package publishes: `["../../tsconfig.base.json", "@scope/host/tsconfig.base.json"]`
- Published layers extend nothing outside their tarball, as a relative path into the workspace fails with `TS5083` for every consumer
- Package solution `tsconfig.json` files hold `"files": []` and `references`, extending the base for its `composite` (`TS6306`) and `outDir`
- Preset files holding one flag are never a layer, since `extends` replaces array options such as `types` and `lib` and consumers restate them anyway
- Root `tsconfig.base.json` holds `erasableSyntaxOnly`, `verbatimModuleSyntax`, `composite`, `module: "nodenext"`, and `esnext` target and lib
- `erasableSyntaxOnly` keeps sources runnable under Node's own type stripping
- Effect code leaves `isolatedDeclarations` off, as it refuses inferred exports
- `rewriteRelativeImportExtensions` stays unset, as it rejects `#/` subpath specifiers with `TS2877`
- `--checkers` sets parallel checkers per project, `--builders` parallel projects under `--build`, and `--stopBuildOnErrors` ends at the first failure
- Programs drive the native compiler through `@typescript/native/sync`, `async`, `ast`, `fs`, `path`, `wasm`, and `vscode`
- `@typescript/native/{sync,async}/transport` carry custom transports, and `schemas/*.schema.json` hold config and content mapper schemas
- `typescript` resolves to a 6.0 alias wherever a tool loads the classic compiler API by name
- Use `typescript:debugging` for compiler profiling

## [03]-[BUNDLING_AND_SEA]

Libraries compile file by file through `tsc --build`, and a bundle serves a host that loads one file:
- Vite bundles with Rolldown, configured by `build.rolldownOptions` and `optimizeDeps.rolldownOptions`
- Vite configs hold only erasable syntax and load with `--configLoader native`, skipping the bundled temp copy
- Shared `config` hook keys Vite's workspace cache by package name. `node_modules/.vite` stays empty
- Server and CLI bundles inline every dependency (`environments.ssr.resolve.noExternal: true`), and only `node:*` builtins stay external
- `node --build-sea <config.json>` writes one executable, and `useVfs` with `useCodeCache` embeds V8 code cache for every archived module
- `--build-sea` runs on a nodejs.org binary of the same version, as Nix `nodejs-slim` links `/nix/store` libz, libuv, llhttp, and abseil
- `execArgv` holds every launch flag of an executable, and `execArgvExtension: 'none'` stops `NODE_OPTIONS` and arguments from adding more
- `strip -x` then `codesign --force --sign -` follow on macOS, where an unsigned executable is killed at launch
- `getAsset` and `getAssetKeys` of `node:sea` read embedded `assets`

```json
{
    "main": "app.mjs",
    "mainFormat": "module",
    "output": "app",
    "useVfs": true,
    "useCodeCache": true,
    "vfsArchive": "app.zip",
    "execArgv": ["--enable-source-maps", "--disable-warning=ExperimentalWarning", "--report-on-fatalerror", "--report-uncaught-exception"],
    "execArgvExtension": "none"
}
```
