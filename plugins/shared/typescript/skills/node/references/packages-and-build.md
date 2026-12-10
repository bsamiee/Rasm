# [NODE_PACKAGES_AND_BUILD]

Packages run from source in the workspace and from compiled files once published.

## [01]-[MANIFESTS]

Manifests export each module as a `.ts` subpath, and `publishConfig` points the published form at `dist`:
- Importers name a module (`@scope/catalog/document`), as a package without a `.` entry evaluates only what it uses
- `"#/*"` in `imports` resolves files of the package itself
- `null` entries close internal folders
- `sideEffects` and `engines.node` state what bundlers and installers read

```json
{
    "name": "@scope/catalog",
    "type": "module",
    "sideEffects": false,
    "engines": { "node": ">=<min-node>" },
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "imports": {
        "#/*": "./*.ts"
    },
    "exports": {
        "./document": "./document.ts",
        "./index": null,
        "./internal/*": null,
        "./package.json": "./package.json"
    },
    "publishConfig": {
        "access": "public",
        "provenance": true,
        "imports": {
            "#/*": "./dist/*.js"
        },
        "exports": {
            "./document": "./dist/document.js",
            "./package.json": "./package.json"
        }
    }
}
```

## [02]-[TSCONFIG]

Presets compose through an `extends` array, and a package states only what differs:

```json
{
    "extends": ["../../tsconfig.base.json", "../../tsconfig.node.json"],
    "include": ["./**/*.ts"],
    "references": [{ "path": "../core" }]
}
```

- Shared presets hold `erasableSyntaxOnly`, `verbatimModuleSyntax`, `composite`, `module: "nodenext"`, and `lib: ["esnext"]`
- `erasableSyntaxOnly` keeps sources runnable under Node's own type stripping
- Effect code leaves `isolatedDeclarations` off, as it refuses inferred exports
- `--checkers` sets parallel checkers per project, `--builders` parallel projects under `--build`, and `--stopBuildOnErrors` ends at the first failure
- Programs drive the compiler through `typescript/sync`, `async`, `ast`, and `wasm`
- Use `typescript:debugging` for compiler profiling

## [03]-[BUNDLING_AND_SEA]

Libraries compile file by file through `tsc --build`, and a bundle serves a host that loads one file:
- Vite bundles with Rolldown, configured by `build.rolldownOptions` and `optimizeDeps.rolldownOptions`
- Library and server bundles leave `effect` and `node:*` external, as a second copy of `effect` duplicates every service key
- `node --build-sea <config.json>` writes one executable from a bundled entry, `mainFormat` naming its module format
- `useCodeCache` stores compiled bytecode in the executable
- `codesign --sign - <output>` follows on macOS, where an unsigned executable is killed at launch
- `getAsset` and `getAssetKeys` of `node:sea` read embedded `assets`

```json
{
    "main": "./dist/cli.mjs",
    "mainFormat": "module",
    "output": "./dist/app",
    "disableExperimentalSEAWarning": true,
    "useCodeCache": true,
    "assets": {
        "schema.json": "./assets/schema.json"
    }
}
```
