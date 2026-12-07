# [NODE_PACKAGES_AND_BUILD]

Source-first ESM package manifests, multi-`extends` `tsconfig` presets, Rolldown and Vite bundling, and single-executable packaging for Node.

## [01]-[MANIFESTS]

- Set `"type": "module"`, `"sideEffects"`, and `"engines.node"`, omitting `main`, `module`, and `types`
- Export `.ts` subpaths directly in `exports` without a root `.` barrel, include `"./package.json"`, and map `"#/*": "./*.ts"` in `imports`
- Rewrite `imports` and `exports` to `./dist/*.js` in `publishConfig` and publish `"files": ["dist/**/*.js", "dist/**/*.d.ts"]` without maps
- Block internal subpaths with `null` entries (`"./internal/*": null`) to prevent consumers from importing private files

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

- Compose presets through multi-entry `extends` arrays using `${configDir}` and keep only non-default overrides in package `tsconfig.json`
- Place `erasableSyntaxOnly`, `verbatimModuleSyntax`, `composite`, `module: "nodenext"`, and `lib: ["esnext"]` in the shared base preset
- Run `.ts` sources directly under Node `amaro` type stripping; omit `enum`, runtime `namespace`, parameter properties, and `@decorator` syntax
- Omit `isolatedDeclarations` (breaks Effect inference), `declarationMap`, `rewriteRelativeImportExtensions`, `baseUrl`, and `outFile`
- Omit removed options (`importsNotUsedAsValues`, `preserveValueImports`) and resolve internal paths via `#/*` in `package.json` `imports`

| [INDEX] | [FLAG]                                     | [PURPOSE]                                                      |
| :-----: | :----------------------------------------- | :------------------------------------------------------------- |
|  [01]   | `--checkers <n>`                           | Tune parallel type-checker worker count on large workspaces    |
|  [02]   | `--builders <n>`                           | Tune parallel project-reference build workers under `-b`       |
|  [03]   | `--stopBuildOnErrors`                      | Halt composite `-b` graph immediately on first failing project |
|  [04]   | `--pprofDir <dir>`                         | Emit CPU and memory pprof profiles for compiler hotspots       |
|  [05]   | `--disableDynamicImportExtensionRewriting` | Preserve specifier text inside dynamic `import()` expressions  |

```json
{
    "extends": ["../../tsconfig.base.json", "../../tsconfig.node.json"],
    "include": ["./**/*.ts"],
    "references": [{ "path": "../core" }]
}
```

## [03]-[BUNDLING_AND_SEA]

- Use Vite with Rolldown (`build.rolldownOptions`) and Oxc transforms for browser bundles, worker bundles, or standalone Node binaries
- Keep workspace libraries unbundled through `tsc -b` unless a target host requires a single bundle
- Mark `node:*` specifiers and runtime peer dependencies external in library bundles to prevent duplicate Effect instances
- Build standalone single-executable Node binaries with `--build-sea <config.json>` targeting one bundled ESM or CJS entry
- Read embedded assets at runtime through `node:sea` (`isSea`, `getAsset`, `getAssetAsBlob`, `getAssetKeys`, `getRawAsset`)
- Set `disableExperimentalSEAWarning: true` and `useCodeCache: true` in SEA configuration files when distributing CLI binaries

```json
{
    "main": "./dist/cli.mjs",
    "output": "./dist/app",
    "disableExperimentalSEAWarning": true,
    "useCodeCache": true,
    "assets": {
        "schema.json": "./assets/schema.json"
    }
}
```
