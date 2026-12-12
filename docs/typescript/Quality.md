# [QUALITY]

Linting, custom rules, stylesheets, markup, bundles, and package checks of TypeScript projects.

- Use `docs/Quality.md` for checker choice, runners, and conditions of a rule

## [01]-[CHECKERS]

Each checker reads one kind of input and owns defects visible in it:

| [INDEX] | [CHECKER]                    | [READS]                            | [OWNS]                                                    |
| :-----: | :--------------------------- | :--------------------------------- | :-------------------------------------------------------- |
|  [01]   | `tsc` (`@typescript/native`) | Program of one tsconfig            | Types, emit, unresolved names, unused locals              |
|  [02]   | `oxlint`                     | One file, its types through `tsrs` | Language, import, promise, test, and `effecttsgo` defects |
|  [03]   | `@rasm/oxlint`               | One file, its scopes               | Aliasing, indirection, module shape, Effect composition   |
|  [04]   | `oxfmt`                      | One file                           | Layout and import order                                   |
|  [05]   | `stylelint`                  | One stylesheet, its theme files    | Tokens, layers, logical properties                        |
|  [06]   | `html-validate`, `axe-core`  | Rendered markup                    | Conformance and accessibility                             |
|  [07]   | `knip`                       | Every workspace package            | Unused files, exports, and dependencies, import cycles    |
|  [08]   | `jscpd`                      | Every source file                  | Copied code                                               |
|  [09]   | `publint`                    | Packed archive                     | `exports`, `imports`, and entry files a consumer resolves |
|  [10]   | `nx conformance`             | Project graph, manifests, configs  | Dependency direction, targets, tsconfig and export maps   |

## [02]-[LINT_CONFIGURATION]

`.config/oxlint.config.ts` turns every category on as an error, so new native rules report at each upgrade and each `off` row states a decision:

| [INDEX] | [ROWS_OFF]                                                          | [REASON]                                                           |
| :-----: | :------------------------------------------------------------------ | :----------------------------------------------------------------- |
|  [01]   | Length, count, and branch limits (`max-lines`, `complexity`)        | Splitting logic over helpers satisfies them                        |
|  [02]   | `no-undef`, `no-redeclare`, `typescript/consistent-return`          | Compiler reports them from types                                   |
|  [03]   | `max-params`, `max-nested-callbacks`                                | `@rasm/oxlint` forms count generators and skip inferred signatures |
|  [04]   | `unicorn/consistent-function-scoping`                               | Moves a function away from its one caller                          |
|  [05]   | `no-ternary`, `no-undefined`, `oxc/no-optional-chaining`            | Refuse expression forms code is written in                         |
|  [06]   | `unicorn/no-array-reduce`, `unicorn/no-array-callback-reference`    | Refuse functional forms                                            |
|  [07]   | `effecttsgo/prefer-effect-array`, `effecttsgo/prefer-effect-string` | Replace native members with longer equals                          |
|  [08]   | `typescript/unbound-method`, `typescript/no-unsafe-enum-assignment` | Report correct code                                                |

Rows needing a fact their file does not state:
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service`, so Effect defects come from `oxlint` alone
- `respectEslintDisableDirectives: false` ignores suppression comments, and `no-warning-comments` reports them with `@ts-` directives
- `no-restricted-imports` names each package another dependency replaces, its message stating the replacement
- `no-restricted-properties` and `no-restricted-globals` own members banned by name, in place of a custom rule per member
- `*.es5.ts` files run in hosts without current syntax, so overrides turn off rules asking for it
- Overrides match files by role (`**/*.test.ts`, `**/*.worker.ts`, `**/version-actions.ts`), never by project

## [03]-[CUSTOM_RULES]

`products/developer/oxlint/` publishes rules and a `recommended` preset, one rule per module under the concept it checks (`bindings`, `control-flow`, `effects`, `schemas`):

| [INDEX] | [CONCEPT]      | [DEFECTS]                                                                                                  |
| :-----: | :------------- | :--------------------------------------------------------------------------------------------------------- |
|  [01]   | `bindings`     | Second name for one value, values packed into one destructuring, declaration with one reader               |
|  [02]   | `collections`  | Quadratic dedupe, sort for a minimum, joined strings as keys, index ranges by hand                         |
|  [03]   | `control-flow` | `let`, loops, `else`, immediately called functions, conditions lifted into `Option`, matches doing nothing |
|  [04]   | `effects`      | Nested or early runs, promises in effects, ignored exit codes, untraced last steps                         |
|  [05]   | `functions`    | Fourth positional parameter, fourth callback level                                                         |
|  [06]   | `modules`      | Second export, members forwarding a binding, re-exports                                                    |
|  [07]   | `schemas`      | Schemas built per call, types copied from schemas, unreachable union members                               |
|  [08]   | `types`        | Predicates and row types stating facts nothing checks                                                      |
|  [09]   | `web`          | Listeners nothing removes, effects in render functions                                                     |

Rule modules call shared readers of `ast/`, which hold each decision once:
- `Members.uses` lists references to Effect members per file, following aliases and namespace imports, and every rule shares one pass
- `Pipes` reads `f(x, g)`, `x.pipe(g)`, and `pipe(x, g)` as one step with a subject and arguments
- `Scopes` resolves bindings, their references, and whether a function holds values of its enclosing scope

Oxlint runs JavaScript rules under its own costs and limits:

| [INDEX] | [FACT]                                                           | [RULE_FORM]                                                  |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Entering JavaScript for a node costs more than a rule's own code | Visit `Program` and read an index, or one uncommon node type |
|  [02]   | Wildcard and field selectors visit every node                    | Selectors ending in a node type                              |
|  [03]   | Scope analysis runs once per file, at first read                 | Scopes read after a syntax test passes                       |
|  [04]   | `createOnce` refuses `options` and `sourceCode` while it runs    | `create`, with equal speed                                   |
|  [05]   | Rules receive syntax and scopes without types                    | `effecttsgo` or type-aware native rule for a type fact       |
|  [06]   | Plugin modules load in every run                                 | No `effect` import, whose load outweighs most rules          |

Rule work follows these steps:
1. Search native rules with `oxlint -c .config/oxlint.config.ts --rules` and restriction rows, writing code for a defect neither states
2. Write `tests/products/developer/oxlint/rules.test.ts` cases through `RuleTester` of `oxlint/plugins-dev`, nearest correct code included
3. Add the rule to `plugin.ts` and `configs/recommended.ts`
4. Read every report over the repository, as a false report appears there before a test states it
5. Measure with `oxlint --debug=timings -f default`
6. Give a fix only where the edit keeps meaning in every reported case

## [04]-[STYLESHEETS]

`.config/stylelint.config.ts` composes presets of `@rasm/stylelint` over CSS files of libraries and products:
- Colors, easings, and lengths a theme names are tokens, and `oklch()` is the color form tokens take
- Logical properties replace physical ones in every writing direction
- Every rule sits in a named cascade layer, so order comes from `@layer` and never from specificity
- `@csstools/css-syntax-patches-for-csstree` supplies grammar for syntax newer than `css-tree`
- `NODE_OPTIONS=--throw-deprecation` fails a run on a plugin calling a removed Stylelint member

## [05]-[MARKUP]

Tests check markup a page renders, as lint rules read templates alone:
- `assertValidHtml` of `@rasm/testing/web/html` validates `HtmlServer` output with `html-validate:recommended`
- `Accessibility.assert` of `@rasm/testing/web/accessibility` runs `axe-core` over WCAG 2.2 AA tags in browser suites
- End-to-end suites run `@axe-core/playwright` over the same tags once landmarks render

## [06]-[BUNDLES]

`@rasm/vite/checks` fails a build on what bundlers print as warnings:
- `checks.circularDependency` reports cycles entering one bundle
- Rolldown warnings and `hidden` source maps stop the build, dependency folders excluded
- Vite runs PostCSS and minifies with Lightning CSS, as `css.transformer: 'lightningcss'` fails on `pdfjs-dist` stylesheets

## [07]-[PACKAGES]

Checks over more than one package run as Nx targets:
- `.config/knip.config.ts` derives entry files from manifests, Nx targets, and Vite configurations, and `treatConfigHintsAsErrors` fails a stale row
- `check--publint` packs a publishable package and reads its archive, so `publishConfig` is checked as a consumer resolves it
- `.config/jscpd.json` compares syntax trees, so renamed copies count and repeated literals do not
- `tools/conformance/typescript/` reads parsed tsconfigs and export maps, and reports options equal to a compiler default
