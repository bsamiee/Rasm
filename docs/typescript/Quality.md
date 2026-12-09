# [QUALITY]

Single-owner quality architecture for TypeScript, CSS, HTML, bundling, package tarballs, Vitest suites, and workspace conformance.

## [01]-[OWNERSHIP_MATRIX]

Each defect category belongs to one tool, reporting every finding as an error with zero disable directives respected:

| [INDEX] | [TOOL]                       | [OWNS]                                                                  |
| :-----: | :--------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `tsc` (`@typescript/native`) | Type checking, emit, project references, Effect LSP inlays              |
|  [02]   | `oxlint` + `tsrs` + `tsgo`   | Type-aware TS, Effect, import, Vitest, Premiere, and `rasm/*` lints     |
|  [03]   | `ast-grep`                   | Structural Effect, UI, Chat, SQL, InDesign, collection, syntax patterns |
|  [04]   | `oxfmt`                      | Formatting and import sorting across TS, JS, CSS, JSON, YAML            |
|  [05]   | `stylelint`                  | CSS nesting, logical mappings, OKLCH tokens, defensive CSS, layers      |
|  [06]   | `vite` / `rolldown`          | Bundling, PostCSS transform, Lightning CSS minify, `@rasm/vite/checks`  |
|  [07]   | `html-validate` + `axe-core` | SSR HTML conformance and browser WCAG 2.2 AA accessibility audits       |
|  [08]   | `knip`                       | Unused files, unused exports, missing deps, static and dynamic cycles   |
|  [09]   | `publint`                    | Packed `.tgz` manifest exports, imports, bins, and ESM resolution       |
|  [10]   | `jscpd`                      | Cross-file AST clone detection (`.config/jscpd.json`)                   |
|  [11]   | `nx conformance`             | Graph boundaries, target conventions, task invariants, tsconfig rules   |
|  [12]   | `vitest`                     | Unit, Effect, Workers, and Playwright browser test execution            |
|  [13]   | `hk`                         | Changed-file format, `tsc`, oxlint, ast-grep, and `commit-msg` checks   |

## [02]-[COMPILER_AND_LINT]

Type checking and linting split responsibilities with zero duplicate runs:
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service` so `tsc` handles types and inlays while Oxlint owns Effect lints
- `.config/oxlint.config.ts` sets all 7 categories to `'error'` with `typeAware`, `denyWarnings`, and `respectEslintDisableDirectives: false`
- Type-aware Oxlint runs on `tsrs` patched by `@effect/tsgo` with `typescript`, `unicorn`, `oxc`, `import`, `promise`, `node`, `effecttsgo`
- Static glob overrides replace dynamic `fs.globSync` scanning in `.config/oxlint.config.ts`
- `no-restricted-imports` bans React, `@effect/platform-*` barrels, `effect/chat/internal/*`, `HtmlServerVite`, chat SDKs, and superseded packages
- `import/no-namespace` refuses namespace imports, `oxc/no-barrel-file` refuses barrels, and `import/no-unassigned-import` uses an allowlist
- `import/no-unassigned-import` permits CSS, `core-js/modules/*`, `sh-syntax/vendors/wasm_exec`, and `effect/schema/SchemaJITCompiler/enable`
- `no-restricted-globals` bans `Buffer`, `chrome`, `queueMicrotask`, `setImmediate`, `clearImmediate`, `clearTimeout`, and `clearInterval`
- `typescript/consistent-type-assertions` enforces `assertionStyle: 'never'` (off in `**/*.es5.ts`); `consistent-type-definitions` stays `'off'`
- `max-depth` caps blocks at 3; `unicorn/no-instanceof-builtins` enables `useErrorIsError`; `unicorn/filename-case` enforces `kebabCase`
- `import/no-nodejs-modules` blocks `node:*` in web/data/docs/graphics/messaging/network/observability libs and web/chrome products
- `import/no-nodejs-modules` excludes `*.node.ts`, `node.ts`, `bun.ts`, configs, codegen, tests, `schema-registry`, and `ssh`
- `vitest/no-standalone-expect` registers `it.effect`, `it.effect.each`, `it.live`, `it.live.each`, `it.scoped`, `it.scopedLive`, and `it.prop`
- `rasm/single-export` allows one exported name per module, off in `version-actions.ts` and multi-schema `Schema.{Class,TaggedClass,Opaque}` modules
- Imperative and redundant ESLint/Unicorn rules stay off where `rasm/no-imperative` or `rasm/no-single-use-declaration` owns them

`tools/oxlint/plugin.ts` migrates all `rasm/*` rules to `createOnce`, importing `@oxlint/plugins`, `effect`, and `@babel/helper-validator-identifier`:

| [INDEX] | [RULE]                                  | [BEHAVIOR]                                                                                 |
| :-----: | :-------------------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `rasm/error-naming`                     | Enforces `*Error` on error classes and `errors.ts` exports, bans `error`/`failure(s).ts`   |
|  [02]   | `rasm/max-nested-callbacks`             | Blocks a fourth nested callback (including bound or returned generators)                   |
|  [03]   | `rasm/max-params`                       | Blocks a fourth positional parameter on repository-owned signatures                        |
|  [04]   | `rasm/no-aliased-binding`               | Blocks renamed import/export specifiers and destructured fields outside scope collisions   |
|  [05]   | `rasm/no-disable-directive`             | Blocks `eslint-disable`, `oxlint-disable`, `@ts-ignore`, `@ts-nocheck`, `@ts-expect-error` |
|  [06]   | `rasm/no-error-reporter-field`          | Blocks `[ErrorReporter.*]` instance fields, requiring prototype getters                    |
|  [07]   | `rasm/no-eval-worker`                   | Blocks `new Worker(source, { eval: true })`                                                |
|  [08]   | `rasm/no-forbidden-encoding-prose`      | Blocks `SchemaGetter.forbidden(...)` on `encode`, requiring `forbiddenEncoding`            |
|  [09]   | `rasm/no-forbidden-layout`              | Blocks `src/`, `internal/`, `index.ts` barrels, `.node.test.ts`, and `.es5.test.ts`        |
|  [10]   | `rasm/no-forwarded-member`              | Blocks exported members renaming a binding, re-exporting an import, or forwarding          |
|  [11]   | `rasm/no-imperative`                    | Blocks `let`, every loop, and every `else` branch                                          |
|  [12]   | `rasm/no-readonly-type-literal-wrapper` | Auto-fixes `Readonly<{ ... }>` wrappers to `readonly` property modifiers                   |
|  [13]   | `rasm/no-reexport-barrel`               | Blocks `export * from` and `export { ... } from` outside `*.d.ts`                          |
|  [14]   | `rasm/no-single-use-declaration`        | Blocks private single-use declarations and hoists non-capturing inner functions            |
|  [15]   | `rasm/no-trivial-const-alias`           | Blocks `const a = b` over an un-reassigned binding                                         |
|  [16]   | `rasm/prefer-schema-opaque`             | Enforces `Schema.Opaque` over struct schemas read via `typeof X.Type` or interfaces        |
|  [17]   | `rasm/schema-issue-expected`            | Rejects leading articles/`Expected` in schema filter/issue text and missing `options` arg  |
|  [18]   | `rasm/seeded-property`                  | Enforces numeric `arbitrary.seed` in `.prop(...)` and `seed` in `fc.assert(...)`           |
|  [19]   | `rasm/single-export`                    | Limits modules to one exported value/type name except `Schema` class groups                |

- `rasm/no-disable-directive` permits `@ts-expect-error` in `**/*.test-d.ts` type test files

## [03]-[AST_GREP_AND_FORMATTING]

`tools/ast-grep/rules/typescript/` enforces 31 structural rules owned by `hk` (`ast-grep`) and the CI `Lint` job (never per-project Nx `check--ast-grep`):

| [INDEX] | [GROUP]       | [RULES]                                                                                                               |
| :-----: | :------------ | :-------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `chat`        | `no-dynamic-interaction-id`                                                                                           |
|  [02]   | `collections` | `no-dedupe-by-index-of`, `no-extremum-by-sort`, `no-range-by-last-index`                                              |
|  [03]   | `effect` (1)  | `no-ambient-read`, `no-catch-all-before-union-member`, `no-discarded-option-map`                                      |
|  [04]   | `effect` (2)  | `no-dropped-tracer-logger`, `no-field-in-log-message`, `no-file-url-by-hand`                                          |
|  [05]   | `effect` (3)  | `no-fold-over-run-collect`, `no-function-scoped-schema`, `no-native-timer`                                            |
|  [06]   | `effect` (4)  | `no-new-error`, `no-piped-fork-interruptibility`, `no-promise-settled-by-hand`                                        |
|  [07]   | `effect` (5)  | `no-run-in-effect-callback`, `no-run-outside-program`, `no-string-joined-path`                                        |
|  [08]   | `effect` (6)  | `no-untraced-trailing-step`, `no-void-effect-arm`, `require-exit-code-decision`                                       |
|  [09]   | `indesign`    | `no-script-source-template`                                                                                           |
|  [10]   | `sql`         | `no-asserted-row-type`, `no-sql-schema-per-call`                                                                      |
|  [11]   | `syntax`      | `no-unchecked-type-predicate`, `no-undetached-listener-tsx`                                                           |
|  [12]   | `ui`          | `no-component-or-mount-in-render`, `no-dom-globals-in-pure-ui`, `no-dynamic-html-raw`, `no-effect-run-in-ui-callback` |

Formatting and changed-file hooks:
- `.oxfmtrc.json` configures `oxfmt` (`printWidth: 320`, `singleQuote: true`, `sortImports: { newlinesBetween: false }`) and ignores Markdown and TOML
- `.config/hk.pkl` owns `oxfmt` (after `ryl` and `stylelint`), `ast-grep`, `oxlint`, and `tsc --build` over changed files' owning tsconfigs
- Parallel workers run `hk check --skip-step automation-diagnostics --skip-step tsc` and leave `nx` and `tsc --build` to serialized checks

## [04]-[CSS_AND_BUNDLING]

Stylelint (`.config/stylelint.config.ts`) enforces strict CSS standards with `ignoreDisables: true` and `NODE_OPTIONS=--throw-deprecation`:
- `languageOptions.directionality` pairs with `property-layout-mappings`, `value-keyword-layout-mappings`, and `unit-layout-mappings: 'flow-relative'`
- `defensive-css` enforces `no-accidental-hover`, `no-list-style-none`, `no-unsafe-clamp-font-size`, `no-unsafe-will-change`, `require-focus-visible`
- `defensive-css` enforces `require-forced-colors-focus`, `require-dynamic-viewport-height`, and `require-overscroll-behavior`
- `@projectwallace/stylelint-plugin` enforces `no-anonymous-layers`, `no-duplicate-data-urls`, and browser-hack bans
- Grammar uses `@csstools/css-syntax-patches-for-csstree`: hex and named colors stay banned, `oklch()` is allowed, and colors/easings use tokens
- `rasm/grid-minmax` enforces `minmax(0, <n>fr)` on grid tracks, and `rasm/document-*` enforces `px` font bans, `@layer`, and custom media
- `selector-class-pattern` enforces kebab-case (permitting `.textLayer` for `pdfjs-dist`), and `selector-disallowed-list` bans `.react-aria-*`

Vite and Rolldown bundling rules:
- CSS uses Vite's PostCSS transformer with Lightning CSS minification; `css.transformer: 'lightningcss'` crashes on `pdfjs-dist` CSS
- `@rasm/vite/checks` enables `rolldownOptions.checks.circularDependency` and `experimental: { lazyBarrel: true, importAttributes: true }`
- `@rasm/vite/checks` disables `checks.bundlerTimings` and fails builds on Rolldown warnings or `hidden` maps, ignoring `node_modules` noise
- `@rasm/vite/checks` resolves Vite-queried `#/` internal specifiers (`#/style.css?inline`)
- Hybrid emitting TS and Vite projects emit `build--typescript` (`@rasm/nx-typescript:build`) and `build--vite` (`nx:run-commands`) under `build`

## [05]-[HTML_AND_ACCESSIBILITY]

SSR markup validation and browser accessibility audits replace JSX lint rules:
- `assertValidHtml` of `@rasm/testing/web/html` checks `HtmlServer.renderToHtml` and `HtmlServer.document` output against `html-validate:recommended`
- `assertValidHtml` flags IE `if` and `endif` comments and ids outside CSS identifier form
- `Accessibility.assert` of `@rasm/testing/web/accessibility` runs `axe-core` over WCAG 2.2 AA tags (`wcag2a` through `wcag22aa`)
- Playwright end-to-end suites run `@axe-core/playwright` over `Accessibility.tags` after awaiting rendered landmarks

## [06]-[GRAPH_TARBALLS_AND_SUITES]

Workspace integrity, tarball checks, conformance, and test runner configuration:
- `.config/knip.config.ts` enables `treatConfigHintsAsErrors`, `cycles: { dynamicImports: true }`, `rules: { cycles: 'error' }`, and unused exports
- `.config/knip.config.ts` derives web entries from `hosting.config.ts`, CSS assets via custom CSS compiler, and `chromeExtension`/`claudeCodePlugin`
- `.config/knip.config.ts` derives `ignoreDependencies` from `nx.targets.*.inputs[].externalDependencies` and tracks `**/*.{worker,entry}.ts`
- `@rasm/nx-typescript` splits `check` into `check--typescript` and `check--publint` (`publint --strict`) on publishable packages with oxlint/`noEmit`
- `jscpd` runs under root `check--jscpd` at `minNodes: 210` and `similarity: 0.8` across TS, JS, Python, Rust, Swift, C#, C++, and Java
- `tools/conformance/` enforces `boundaries`, `targets`, `tasks`, and `workspace` rules via `rasm:check--conformance` (`nx conformance:check`)
- `vitest.config.ts` sets `fsModuleCachePath`, `forceRerunTriggers`, `pool: 'threads', isolate: false`, and `bounded` timeouts on `forks`
