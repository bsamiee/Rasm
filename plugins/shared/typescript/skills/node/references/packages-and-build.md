# [NODE_PACKAGES_AND_BUILD]

Packages run from source in the workspace and from compiled files once published.

## [01]-[MANIFESTS]

`exports` and `imports` point at `.ts` source, so Node, `tsc`, and Vite resolve sibling packages without a build:
- Importers name a module (`@scope/catalog/document`), as a package without a `.` entry evaluates only what it uses
- `"#/*"` in `imports` resolves files of the package itself
- `exports` is a closed one-to-one map of public modules, and no internal folder exists to close
- Nx's pack executor rewrites nested `exports` and `imports` in the staged manifest to point to compiled files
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

Root `tsconfig.json` points to one config per runtime in `.config/typescript`. Each extends `base.json` and states its `types`, `lib`, files, and `references`:

```json
{
    "extends": "./base.json",
    "compilerOptions": { "types": ["node"] },
    "include": ["../../tools", "../../**/*.node.ts"],
    "references": [{ "path": "./universal.json" }]
}
```

- Files take their runtime from their folder or suffix, and packages running on Node alone take no `.node.ts` suffix
- `references` name each runtime holding files these files import, and an import of any other listed file fails with `TS6307`
- Root `tsconfig.json` holds `"files": []` and references every runtime, where editors look up the program of a file
- Referenced configs require `composite` (`TS6306`), without which an editor takes any program importing the file
- `types` resolve from the folder of their config, so the root manifest holds each package they name
- `extends` replaces array options such as `types` and `lib`, so a layer states the whole array
- Published layers extend nothing outside their tarball, as a relative path into the workspace fails with `TS5083` for every consumer
- `base.json` holds `erasableSyntaxOnly`, `verbatimModuleSyntax`, `composite`, `module: "nodenext"`, and `esnext` target and lib
- `erasableSyntaxOnly` keeps sources runnable under Node's own type stripping
- Effect code leaves `isolatedDeclarations` off, as it refuses inferred exports
- `rewriteRelativeImportExtensions` stays unset, as it rejects `#/` subpath specifiers with `TS2877`
- `--checkers` sets parallel checkers per program, and one checker takes the least CPU
- Tools drive the native compiler through `@typescript/native/sync`, `async`, `ast`, `fs`, `path`, `wasm`, and `vscode`
- `@typescript/native/{sync,async}/transport` carry custom transports, and `schemas/*.schema.json` hold config and content mapper schemas
- `typescript` resolves to a 6.0 alias wherever a tool loads the classic compiler API by name
- Use `typescript:typescript-debugging` for compiler profiling

## [03]-[BUNDLING_AND_SEA]

Published libraries emit one `.js` and `.d.ts` per source, and a bundle serves a host that loads one file:
- Vite bundles with Rolldown, configured by `build.rolldownOptions` and `optimizeDeps.rolldownOptions`
- Vite configs hold only erasable syntax and load with `--configLoader native`, skipping the bundled temp copy
- Shared `config` hook keys Vite's workspace cache by package folder. `node_modules/.vite` stays empty
- Rolldown reports `INEFFECTIVE_DYNAMIC_IMPORT` where another module imports a lazy module statically, so a lazy dependency has one importer
- Server and CLI bundles inline every dependency (`environments.ssr.resolve.noExternal: true`), and only `node:*` builtins stay external
- `node --build-sea <config.json>` writes one executable, and `useVfs` with `vfsArchive` mounts a ZIP archive of its files
- `useCodeCache` with `useVfs` embeds compiled code Node never reads at startup, adding build time and size alone
- `main` calls `enableCompileCache()`, awaits an `import()` of the archived bundle and calls `flushCompileCache()`, so later starts skip compilation
- `--build-sea` runs on a nodejs.org binary of the same version, as Nix `nodejs-slim` links `/nix/store` libz, libuv, llhttp, and abseil
- `execArgv` holds every launch flag of an executable, and `execArgvExtension: 'none'` stops `NODE_OPTIONS` and arguments from adding more
- `strip -x` then `codesign --force --sign -` follow on macOS, where an unsigned executable is killed at launch
- `getAsset` and `getAssetKeys` of `node:sea` read embedded `assets`

```json
{
    "main": "app.main.mjs",
    "mainFormat": "module",
    "output": "app",
    "useVfs": true,
    "vfsArchive": "app.zip",
    "execArgv": ["--enable-source-maps", "--disable-warning=ExperimentalWarning", "--report-on-fatalerror", "--report-uncaught-exception"],
    "execArgvExtension": "none"
}
```
