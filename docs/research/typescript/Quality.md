# [QUALITY]

Research record of the single-owner quality design for TypeScript, CSS, HTML, bundling, package tarballs, Vitest suites, conformance, and Effect UI DevTools, with versions and paths as they stood then; `docs/Quality.md` and the configuration files it names hold the current owners.

## [01]-[OWNERSHIP_MATRIX]

Each defect category belongs to one tool, reporting every finding as an error with zero disable directives respected:

| [INDEX] | [TOOL]                       | [VERSION]                     | [OWNS]                                                                 |
| :-----: | :--------------------------- | :---------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `tsc` (`@typescript/native`) | `7.1.1-rc`                    | Type checking, emit, project references, Effect LSP inlays             |
|  [02]   | `oxlint` + `tsrs` + `tsgo`   | `1.96.0` / `tsrs9` / `0.76.0` | Type-aware TS, Effect, import, Vitest, Premiere, and `rasm/*` lints    |
|  [03]   | `ast-grep`                   | `sgconfig.yml`                | Structural Effect, UI, Chat, SQL, collection, and syntax patterns      |
|  [04]   | `oxfmt`                      | `0.81.0`                      | Formatting and import sorting across TS, JS, CSS, JSON, YAML           |
|  [05]   | `stylelint`                  | `18.2.0`                      | CSS nesting, logical mappings, OKLCH tokens, defensive CSS, layers     |
|  [06]   | `vite` / `rolldown`          | `8.4.1` / `1.4.0`             | Bundling, PostCSS transform, Lightning CSS minify, `@rasm/vite/checks` |
|  [07]   | `html-validate` + `axe-core` | `11.27.0` / `4.14.1`          | SSR HTML conformance and browser WCAG 2.2 AA accessibility audits      |
|  [08]   | `knip`                       | `6.53.0`                      | Unused files, unused exports, missing deps, static and dynamic cycles  |
|  [09]   | `publint`                    | `0.3.25`                      | Packed `.tgz` manifest exports, imports, bins, and ESM resolution      |
|  [10]   | `jscpd`                      | `.config/jscpd.json`          | Cross-file AST clone detection (210 nodes, 0.8 similarity)             |
|  [11]   | `nx conformance`             | `tools/conformance`           | Graph boundaries, target conventions, task invariants, tsconfig rules  |
|  [12]   | `vitest`                     | `5.2.0-beta.1`                | Unit, Effect, Workers, and Playwright browser test execution           |
|  [13]   | `hk`                         | `.config/hk.pkl`              | Changed-file format, `tsc`, oxlint, and `commit-msg` scope validation  |

## [02]-[COMPILER_AND_LINT]

Type checking and linting split responsibilities with zero duplicate runs:
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` handles types and inlays while Oxlint owns Effect lints
- `.config/oxlintrc.json` sets all 7 categories to `"error"` with `typeAware`, `denyWarnings`, `reportUnusedDisableDirectives`, and no disables
- Type-aware Oxlint runs on `tsrs` (`7.1.0-beta.tsrs9`) patched by `@effect/tsgo` (`effecttsgo` plugin), with `typescript`, `unicorn`, `oxc`, `import`
- `react` and `jsx-a11y` stay absent; `no-restricted-imports` bans React, `@effect/platform-*` barrels, `effect/chat/internal/*`, `HtmlServerVite`
- `import/no-namespace` refuses `import * as` and `import type * as`, `oxc/no-barrel-file` at threshold 0 every `export *` and `export * as`
- `no-restricted-imports` bans raw chat SDKs (`discord.js`, `@slack/*`, `botbuilder`, `grammy`, `telegraf`, `whatsapp-web.js`) and superseded libs
- `no-restricted-globals` bans `Buffer`, `chrome`, `queueMicrotask`, `setImmediate`, `clearImmediate`, `clearTimeout`, and `clearInterval`
- `typescript/consistent-type-assertions` enforces `assertionStyle: "never"` (off in `**/*.es5.ts`); `consistent-type-definitions` stays `"off"`
- `max-depth` caps blocks at 3; `no-instanceof-builtins` includes DOM/Event with `useErrorIsError`
- `rasm/max-nested-callbacks` caps callbacks at 3 and reads a generator its call binds or returns as its declaration's body
- `rasm/max-params` caps owned signatures at 3 with rest tuples, passing overrides, construct signatures, and callbacks a callee types
- `import/no-nodejs-modules` blocks `node:*` imports across browser apps, Chrome extensions, `@rasm/web-extension`, `@rasm/web-ui`, `@rasm/web-media`, `@rasm/pdf/viewer/pdfjs`, and `@rasm/pdf/viewer/reader`
- `vitest/no-standalone-expect` registers `it.effect`, `it.effect.each`, `it.live`, `it.live.each`, `it.scoped`, `it.scopedLive`, and `it.prop`
- `rasm/single-export` allows one exported name per module, off in `version-actions.ts`, where Nx reads `afterAllProjectsVersioned`
- `prefer-const`, `init-declarations`, and `import/no-mutable-exports` stay off, as `rasm/no-imperative` reports every `let`
- `guard-for-in`, `no-await-in-loop`, `no-loop-func`, `no-unreachable-loop`, and `typescript/prefer-for-of` stay off under `rasm/no-imperative`
- `no-else-return`, `no-lonely-if`, and `unicorn/prefer-ternary` stay off, as `rasm/no-imperative` reports every `else`
- `rasm/no-forwarded-member` passes keys an import or global binds, keys sibling holders share, field maps read whole, and nested chains
- `rasm/no-aliased-binding` passes a field renamed from a key outside camelCase, or a key its scope declares or reads or `no-shadow` refuses to bind
- `rasm/no-single-use-declaration` counts a read inside an exported holder as its export, and passes generic functions and `this`-typed interfaces
- `rasm/no-single-use-declaration` passes a generic alias whose inline copy loses distribution or a constraint at its one read
- `unicorn/consistent-function-scoping` stays off, as `rasm/no-single-use-declaration` inlines an inner function read once and hoists the rest

`tools/oxlint/plugin.ts` holds the `rasm` plugin and imports `@oxlint/plugins`, `effect`, and `@babel/helper-validator-identifier` alone:

| [INDEX] | [RULE]                                  | [BEHAVIOR]                                                                                   |
| :-----: | :-------------------------------------- | :------------------------------------------------------------------------------------------- |
|  [01]   | `rasm/max-nested-callbacks`             | Blocks a fourth nested callback                                                              |
|  [02]   | `rasm/max-params`                       | Blocks a fourth positional parameter on a signature the repository owns                      |
|  [03]   | `rasm/no-aliased-binding`               | Blocks renamed import and export specifiers and renamed destructured fields                  |
|  [04]   | `rasm/no-eval-worker`                   | Blocks `new Worker(source, { eval: true })`                                                  |
|  [05]   | `rasm/no-forwarded-member`              | Blocks exported members renaming a binding, re-exporting an import, or forwarding a member   |
|  [06]   | `rasm/no-imperative`                    | Blocks `let`, every loop, and every `else` branch                                            |
|  [07]   | `rasm/no-readonly-type-literal-wrapper` | Auto-fixes `Readonly<{ ... }>` wrappers to `readonly` property modifiers                     |
|  [08]   | `rasm/no-single-use-declaration`        | Blocks private functions, types, and module literals read once, and inner functions to hoist |
|  [09]   | `rasm/no-trivial-const-alias`           | Blocks `const a = b` over a binding no statement reassigns                                   |
|  [10]   | `rasm/prefer-schema-opaque`             | Enforces `Schema.Opaque` over struct schemas read as `typeof X.Type` or iface                |
|  [11]   | `rasm/single-export`                    | Limits each module to one exported name across values and types                              |

## [03]-[AST_GREP_AND_FORMATTING]

`tools/ast-grep/rules/typescript/` caught these patterns until `oxlint-plugin-taraz` absorbed them, as its rules read scopes and import sources a syntax pattern misses:
- `effect/no-run-in-effect-callback.yml` catches `Effect.run*` in `map`/`sync`/`promise`/`tap`/`try`/`Stream.map`/`Ref.update` (beyond `Effect.gen`)
- `effect/no-native-timer.yml` catches `AbortSignal.timeout`, `process.nextTick`, and qualified `globalThis`/`window`/`self` timers
- `effect/no-function-scoped-schema.yml` flags function-scoped `Schema.*`, `UiSchema.TaggedEnum`, `Route.make`, and `Route.union` allocations
- `effect/no-void-effect-arm.yml` flags `Effect.void` as a ternary arm or as an `Option`, `Array`, or `Boolean` `match` handler
- `chat/no-dynamic-interaction-id.yml` enforces static `ChatInteraction` IDs
- `ui/` rules ban component/mount creation in render, `Effect.run*` in UI callbacks, DOM globals in pure `effect/ui`, and dynamic `html.raw`
- `.oxfmtrc.json` configures `oxfmt` (`printWidth: 320`, `singleQuote: true`, `sortImports: { newlinesBetween: false }`) and ignores Markdown/TOML
- `.config/hk.pkl` runs `oxfmt` directly after `ryl` and `stylelint`, inheriting `ignorePatterns` from `.oxfmtrc.json` without custom excludes
- `.config/hk.pkl` runs `tsc --build` over the tsconfig programs owning changed files and type-aware oxlint on them, and consumers other programs own still report through `nx affected`

## [04]-[CSS_AND_BUNDLING]

Stylelint `18.2.0` (`.config/stylelint.config.ts`) enforces strict CSS standards with `ignoreDisables: true` and `NODE_OPTIONS=--throw-deprecation`:
- `languageOptions.directionality` pairs with `property-layout-mappings`, `value-keyword-layout-mappings`, and `unit-layout-mappings: 'flow-relative'`
- `defensive-css` checks `no-accidental-hover`, `no-list-style-none`, `no-unsafe-clamp-font-size`, `no-unsafe-will-change`, `require-focus-visible`
- `defensive-css` enforces `require-forced-colors-focus`, `require-dynamic-viewport-height`, `require-grid-minmax`, and `require-overscroll-behavior`
- `@projectwallace/stylelint-plugin` enforces `no-anonymous-layers`, `no-duplicate-data-urls`, and browser-hack bans
- Grammar derives from `@csstools/css-syntax-patches-for-csstree`: hex/named colors stay banned, `oklch()` alone is allowed, colors/easings use tokens
- Custom gates ban `px` on font/line-height outside Shadow DOM `:host` sheets and require `@layer` wrapping in layered stylesheets
- `selector-class-pattern` enforces kebab-case (permitting `.textLayer` for `pdfjs-dist`), and `selector-disallowed-list` bans `.react-aria-*`

Vite `8.4.1` and Rolldown `1.4.0` bundling rules:
- CSS uses Vite's default PostCSS transformer with Lightning CSS minification; `css.transformer: 'lightningcss'` crashes on `pdfjs-dist` CSS
- `@rasm/vite/checks` enables `rolldownOptions.checks.circularDependency` and `experimental: { lazyBarrel: true, importAttributes: true }`
- `@rasm/vite/checks` turns off `checks.bundlerTimings`, a wall-clock share of plugin hooks that varies with machine load and names no defect
- `@rasm/vite/checks` fails the build on every Rolldown warning and `hidden` maps, dropping cycle, `EVAL`, and directive warnings in `node_modules`
- `@rasm/vite/checks` resolves Vite-queried `#/` internal specifiers (`#/style.css?inline`)

## [05]-[HTML_AND_ACCESSIBILITY]

SSR markup validation and browser accessibility audits replace JSX lint rules:
- `assertValidHtml` of `@rasm/testing/web/html` checks `HtmlServer.renderToHtml` and `HtmlServer.document` output against `html-validate:recommended`
- `assertValidHtml` flags IE `if` and `endif` comments and ids outside CSS identifier form, as effect/ui markers end in `]` and ids open with `_`
- `Accessibility.assert` of `@rasm/testing/web/accessibility` runs `axe-core` over the WCAG 2.2 AA tags `Accessibility.tags` lists (`wcag2a` through `wcag22aa`)
- Playwright end-to-end suites run `@axe-core/playwright` over `Accessibility.tags` after awaiting rendered landmarks

## [06]-[GRAPH_TARBALLS_AND_SUITES]

Workspace integrity, tarball checks, conformance, and test runner configuration:
- `.config/knip.config.ts` enables `treatConfigHintsAsErrors`, `cycles: { dynamicImports: true }`, `rules: { cycles: "error" }`, and unused-in-file exports
- `.config/knip.config.ts` takes each Claude Code plugin workspace's entries from its `hooks/hooks.json` modules and `package.json` `files`
- `.config/knip.config.ts` takes each Chrome extension workspace's entries from `chromeExtension.entries`, the pages and service worker its `manifest.json` names, resolved through Vite
- `@rasm/nx-typescript` runs `publint --strict` over publishable packages to lint packed tarballs against `package.json`
- `jscpd` runs under root `check--jscpd` at `minNodes: 210` and `similarity: 0.8` across TS, JS, Python, Rust, Swift, C#, C++, and Java
- `tools/conformance/` checks graph `boundaries`, `targets`, `tasks`, and `workspace` (a tsconfig `exclude` restating the default `outDir` exclusion)
- `vitest.config.ts` sets `allowOnly: false`, `experimental.traceTimeline: true`, `restoreMocks`, `unstubEnvs`, `unstubGlobals`, and worker stacks

## [07]-[UI_DEVTOOLS]

`@effect/ui-devtools@4.2.1` provides time-travel inspection, hot state preservation, MCP and WebMCP tooling, and an interactive component workbench:

| [INDEX] | [ENTRY]                           | [ROLE]                                                                              |
| :-----: | :-------------------------------- | :---------------------------------------------------------------------------------- |
|  [01]   | `DevToolsVite.plugin(options)`    | Vite dev plugin (`@effect/ui-devtools/node`): server, overlay, HMR, `/__workbench/` |
|  [02]   | `DevTools.layer(options)`         | Browser `Layer`: iframe inspector, time travel, optional WebMCP                     |
|  [03]   | `DevToolsHeadless.layerWebSocket` | Streams `MessageLog` frames from DOM-less hosts (OpenTUI) to server                 |
|  [04]   | `DevToolsServer.layer(options)`   | Loopback server (`127.0.0.1:4774`) serving viewer, `/mcp`, `/log`, `/control`       |

DevTools configuration rules:
- `DevToolsVite.plugin` runs in `vite dev` alone, leaving builds, previews, and Vitest untouched; an explicit `DevTools.layer()` takes ownership
- Workbench renders `Case.make` exports matched by `workbench: { cases, setup }` at `/__workbench/`; `effect/ui/testing` runs them in Vitest
- Setting `dispatch: true` or `overlay: { webMcp: { dispatch: true } }` enables agent dispatch; sensitive fields stay masked via `Schema.Redacted`
