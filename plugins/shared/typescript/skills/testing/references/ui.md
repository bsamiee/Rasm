# [UI]

## [01]-[EFFECT_UI_TIERS]

`effect/ui/testing` tests MVU components without a browser across progressive tiers:

| [INDEX] | [TIER] | [MODULES]                                | [VERIFIES]                                             |
| :-----: | :----- | :--------------------------------------- | :----------------------------------------------------- |
|  [01]   | Pure   | `Story` (`make`, `check`, `explore`)     | `init`, `update`, commands, headless parts, log replay |
|  [02]   | View   | `Scene`, `Locator`                       | Rendered element trees, props, children, fallbacks     |
|  [03]   | Full   | `Play`, `TestHost`, `Steps`, `TestQuery` | Mounted runtime, effects, async queries, error bounds  |
|  [04]   | Cases  | `Case.make(component, cases)`            | Reusable scenarios shared with DevTools Workbench      |

Core `effect/ui/testing` rules:
- Run `Story.check`, `Story.explore`, `Story.parts`, and `Story.fromLog` to verify state transitions deterministically without a DOM
- `TestHost.layer()` runs mounted trees in Node; call `TestHost.settle` to drain commands and queries, `setVisible`/`setOnline` for connectivity
- Assert expected errors on `TestHost` via `expectProblem` and `expectFailure`; stub features via `TestHost.stub(feature)`
- `TestHost.formatLog` and `formatTimeline` format `MessageLog` entries; `TestQuery.layer()` inspects recorded `fetches`, `entry`, and `problems`
- Declare `Case.make` records in `*.cases.ts` to drive `Play.fromCase`, `HtmlPlay.fromCase`, `BrowserCase.mount`, and `DevToolsVite.plugin`

## [02]-[HTML_AND_SSR]

`effect/ui/html/testing` extends `effect/ui/testing` for HTML views, SSR hydration parity, and deterministic browser API doubles:
- `HtmlScene` (`make`, `start`) requires `Scope.Scope` alone and renders static HTML views in Node
- `HtmlPlay` (`make`, `fromCase`) runs user steps (`click`, `type`, `keydown`, `submit`) over `TestHost.layer()`, supplying `TestHtmlHost` by default
- `HtmlLocator` queries by ARIA role (`role`, `getByRole`, `queryAllByRole`, `roleOf`, `nameOf`), `label`, and `placeholder`
- `HtmlLocator` reads live states (`dialogState`, `popoverState`, `value`, `checked`)
- `Ssr.ssr(component, props, options)` renders server HTML, hydrates client output, and verifies structural parity between server and client trees
- `BrowserCase.mount(caseRecord)` mounts a `Case` inside real Chromium under Vitest browser mode
- Browser doubles (`TestHtmlHost`, `TestAnimationFrames`, `TestFiles`, `TestGlobalEvents`, `TestImages`, `TestMediaQueries`) control browser APIs
- Trigger `TestAnimationFrames.fire`, `TestFiles.choose`/`dismiss`/`downloads`, `TestImages.load`/`fail`, and `TestMediaQueries.set` deterministically
- Validate SSR markup from `HtmlServer.renderToHtml` or `HtmlServer.document` with `html-validate` in Node

## [03]-[TERMINAL_UI]

`@effect/ui-opentui/testing` tests OpenTUI terminal components in Node:
- `TestOpenTuiEvents` drives FFI-free `TestHost` tests without loading native OpenTUI bindings
- `OpenTuiPlay` scripts interactive terminal flows over `TestHost` and `Case` records
- `OpenTuiTest` renders components against OpenTUI's native test renderer when layout and cell output matter

## [04]-[VITEST_BROWSER]

Vitest browser mode runs real layout, focus, popover, and accessibility checks in headless Chromium via `@vitest/browser-playwright`:

| [INDEX] | [OPTION]                | [VALUE]                                        | [EFFECT]                                            |
| :-----: | :---------------------- | :--------------------------------------------- | :-------------------------------------------------- |
|  [01]   | `provider`              | `playwright()` of `@vitest/browser-playwright` | Chromium driven by Playwright                       |
|  [02]   | `headless`, `instances` | `true`, `[{ browser: 'chromium' }]`            | Headless Chromium per project                       |
|  [03]   | `locators.errorFormat`  | `'aria'` (or `'html'`, `'all'`)                | Prints accessibility tree on locator failures       |
|  [04]   | `traceView`             | `{ mode: 'failure-only', ariaSnapshot: true }` | Captures interactive step traces and ARIA snapshots |
|  [05]   | `screenshotDirectory`   | `<artifacts>/screenshots`                      | Captures failure screenshots                        |

Browser component test rules:
- Mount components via `BrowserHost.mount`, `HtmlHydrate.hydrate`, or `BrowserCase.mount`
- Query via accessible locators (`getByRole(role, { name })`) inside containers; drive keyboard/pointer input via `userEvent` (`vitest/browser`)
- Assert ARIA matchers (`toHaveAccessibleDescription`, `toHaveFocus`, `toBeDisabled`, `toHaveTextContent`) and scan roots with `axe-core` WCAG 2.2 AA

## [05]-[PLAYWRIGHT]

End-to-end suites run built web apps and browser extensions under `playwright.config.ts` with `trace: 'retain-on-failure'`, `screenshot: 'only-on-failure'`, and `--forbid-only`:

```ts
const appTest = test.extend<{ readonly page: Page }, { readonly server: ServedApp }>({
    server: [resource(Effect.provide(startServer, platform)), { scope: 'worker' }],
    baseURL: ({ server: { origin } }, use) => use(origin),
});

const resetTest = appTest.extend<{ readonly resetState: void }>({ resetState: [({ server: { reset } }, use) => reset().then(use), { auto: true }] });
```

`startServer` is a scoped Effect returning `{ origin, reset }`, and `resource` runs an Effect inside a scope closed on fixture teardown:
- Declare worker fixtures `[fn, { scope: 'worker' }]` and resets `{ auto: true }`; built-in overrides (`baseURL`, `context`) take plain functions
- Derive `baseURL` from the worker server origin to target ephemeral ports in `page.goto('/')` and `request`
- Release extra browser contexts via `await using` (`Symbol.asyncDispose`) or `Effect.acquireDisposable`; combine modular fixtures with `mergeTests`
- Run `@axe-core/playwright` (`wcag2a` through `wcag22aa` tags) after landmarks render, comparing mapped `{ id, targets }` against `[]`
- Test Manifest V3 extensions in Chromium (`channel: 'chromium'`, drop `--disable-extensions`, add `--enable-unsafe-extension-debugging`)
- Load unpacked extensions via CDP `Extensions.loadUnpacked`, wait for an `activated` service worker, and uninstall on teardown
