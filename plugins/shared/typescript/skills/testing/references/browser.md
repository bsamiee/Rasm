# [BROWSER]

Suites in a browser: Vitest browser mode over `effect/ui` components, `effect/ui/testing` scenes and DevTools Workbench, Playwright over built products, extensions, and store media, and WebDriver over Firefox.

## [01]-[VITEST_BROWSER]

Browser projects share one `test.browser` option set:

| [INDEX] | [OPTION]                | [VALUE]                                        | [EFFECT]                                            |
| :-----: | :---------------------- | :--------------------------------------------- | :-------------------------------------------------- |
|  [01]   | `provider`              | `playwright()` of `@vitest/browser-playwright` | Chromium driven through Playwright                  |
|  [02]   | `headless`, `instances` | `true`, `[{ browser: 'chromium' }]`            | One headless Chromium per project                   |
|  [03]   | `locators.errorFormat`  | `'aria'`                                       | Missing-element errors print the accessibility tree |
|  [04]   | `screenshotDirectory`   | `<artifacts>/<name>/screenshots`               | Screenshots of failing tests                        |
|  [05]   | `trace`                 | `{ mode: 'retain-on-failure', tracesDir }`     | Trace of each failing test                          |

Suites mount `effect/ui` components through `BrowserHost.mount`, `HtmlHydrate.hydrate`, or `effect/ui/html/testing` (`HtmlScene`, `HtmlPlay`, `BrowserCase`, `Ssr`):
- Pure component logic runs synchronously in Node via `effect/ui/testing` (`TestHost`, `Scene`, `Play`, `Story`) without launching Chromium
- Real layout, focus, popover, and accessibility checks run in Vitest browser mode (`@vitest/browser-playwright`) with `userEvent` and locators
- Locators take a role and accessible name (`getByRole(role, { name })`) and chain inside a container (`alert.getByRole(...)`)
- Matchers read accessibility state: `toHaveAccessibleDescription`, `toHaveFocus`, `toBeDisabled`, `toHaveTextContent`, `not.toBeInTheDocument()`
- `userEvent` of `vitest/browser` drives real input through Playwright (`tab()`, `keyboard(...)`, `dragAndDrop(...)`)
- `@rasm/web-ui/testing/html-validate` (`HtmlValidation.assertValid`) verifies SSR markup from `HtmlServer.renderToHtml` and `HtmlServer.document`
- `@rasm/web-ui/testing/axe` (`Accessibility.assertAccessible`) scans mounted browser trees against WCAG 2.2 AA tags (`wcag2a` through `wcag22aa`)

## [02]-[WORKBENCH_AND_CASES]

`Case.make` from `effect/ui/testing` declares reusable component cases in `*.cases.ts` files that drive both Vitest tests and `@effect/ui-devtools/node` `DevToolsVite.plugin`:
- `DevToolsVite.plugin({ workbench: { cases, setup } })` serves interactive scenes at `/__workbench/` during `vite dev` alone
- `Story` and `HtmlPlay` run exported `Case` records deterministically in Vitest, keeping workbench scenes and assertions synchronized
- Terminal UI components run zero-FFI cases in Node via `@effect/ui-opentui` (`OpenTuiPlay`, `TestOpenTuiEvents`) and `@rasm/tui/testing/harness`

Each kind of case takes the form that observes it:

| [INDEX] | [CASE]                                       | [FORM]                                                      |
| :-----: | :------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | Visual state a reader inspects (empty, open) | `Case.make` in `*.cases.ts` served at `/__workbench/`       |
|  [02]   | Deterministic message and state transitions  | `Story`, `HtmlScene`, `HtmlPlay` in Node Vitest             |
|  [03]   | SSR document conformance                     | `HtmlServer.renderToHtml` + `HtmlValidation.assertValid`    |
|  [04]   | Layout, focus, popovers, and WCAG 2.2 AA     | Vitest browser suite (`@vitest/browser-playwright` + `axe`) |

## [03]-[PLAYWRIGHT_CONFIG]

`playwright.config.ts` declares one project per output kind:

| [INDEX] | [PROJECT] | [MATCHES]           | [USE]                                                                                  |
| :-----: | :-------- | :------------------ | :------------------------------------------------------------------------------------- |
|  [01]   | `test`    | Default `testMatch` | Trace `retain-on-failure`, screenshot `only-on-failure`, html reporter unopened        |
|  [02]   | `media`   | `**/*.media.ts`     | `outputDir` `<output>/media`, scale 2, light, `en-US`, `UTC`, trace and screenshot off |

- Suite settings merge over a shared config through `defineConfig(<shared>, { use })` (`contextOptions.permissions: ['clipboard-read']`)
- `--forbid-only` fails a run holding a `.only` test, and `--output=<output>/test-results` keeps test artifacts beside the reports
- `PLAYWRIGHT_<REPORTER>_OUTPUT_DIR` places html, blob, and perfetto reports over folders a config states
- Playwright empties each project's `outputDir` before a run, so a media run holds no earlier file
- `playwright install chromium` from the locked Playwright installs the Chromium Vitest browser projects and Playwright suites drive
- Suites name their product as a `workspace:*` dev dependency, so a test task depending on `^build` builds it before a run

## [04]-[FIXTURES]

Fixtures take the object form of `test.extend<TestFixtures, WorkerFixtures>({ ... })`, and Effect resources enter through a `resource(scoped)` helper:

```ts
const site = test.extend<{ readonly owner: Page }, { readonly site: Site }>({
    site: [resource(Effect.provide(served, platform)), { scope: 'worker' }],
    baseURL: ({ site: { origin } }, use) => use(origin),
});

const blank = site.extend<{ readonly blank: void }>({ blank: [({ site: { reset } }, use) => reset().then(use), { auto: true }] });
```

`served` and `platform` are the suite's scoped effect and layer starting the product, and `Site` names the `{ origin, reset }` handle `served` returns:
- `resource` runs its effect in a scope, hands the value to `use`, and closes the scope at fixture teardown, releasing every acquisition there
- New worker fixtures take `[fn, { scope: 'worker' }]`, and `auto: true` runs a fixture for every test or worker without naming it
- Overrides of built-ins (`baseURL`, `context`) are plain functions, as `Fixtures` refuses `auto` and `option` on a key Playwright declares
- `baseURL` derived from a worker fixture points `page.goto('/')` and `request` at the served product
- Resets are `auto` fixtures: `blank` empties state before each test, and `shown` publishes content once per worker
- `served` acquires what the product reads (temp folder, bucket, free port) and the product process, racing readiness against exit
- Context fixtures use `Effect.acquireDisposable` over `browser.newContext(...)`; per-test contexts use `await using` (`Symbol.asyncDispose`)
- `mergeTests(it, blank)` joins fixture sets of separate modules into one test function
- Variants extend one set per variant in place of a branch, each binding its own fixture (`viewed` to `page` or `owner`)

## [05]-[ACCESSIBILITY]

Tests extend `test` with fixture `axe`, an `AxeBuilder` of `@axe-core/playwright` over `page` at tags `wcag2a`, `wcag2aa`, `wcag21a`, `wcag21aa`, and `wcag22aa`:

```ts
it('serves the published site with its landmarks and no WCAG A or AA violation', async ({ page, axe, site }) => {
    await site.publish(content);
    await page.goto('/');
    await expect(page.getByRole('main').getByRole('heading', { level: 1 })).toBeVisible();
    const { violations } = await axe.analyze();
    expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
});
```

- Scans follow a wait on rendered landmarks, as a scan of a page still loading passes over content it never saw
- Violations map to rule `id` and `targets` compared with `[]`, so a failure prints each rule and its selectors
- Browser Vitest suites share the same five WCAG 2.2 AA tags through `@rasm/web-ui/testing/axe` (`Accessibility.assertAccessible`)

## [06]-[EXTENSIONS]

Extension suites load the built extension into a persistent Chromium context through these fixtures:

| [INDEX] | [FIXTURE]   | [SCOPE] | [HOLDS]                                                                                                  |
| :-----: | :---------- | :------ | :------------------------------------------------------------------------------------------------------- |
|  [01]   | `built`     | Worker  | Folder and root of the one dependency whose build outputs hold a Manifest V3 `manifest.json`             |
|  [02]   | `launched`  | Worker  | `launchPersistentContext` at `channel: 'chromium'` with extension switches and project `use`             |
|  [03]   | `context`   | Test    | `Extensions.loadUnpacked` at acquisition, `Extensions.uninstall`, unrouting, and page closing at release |
|  [04]   | `extension` | Test    | `worker`, `act`, `toolbar`, `stop`, and `evaluate` once the service worker is `activated`                |

- Extensions require full Chromium (adding a macOS Dock tile); scripts loading none omit `channel` so the headless shell runs without a tile
- `launched` drops Playwright's `--disable-extensions` via `ignoreDefaultArgs` and adds `--enable-unsafe-extension-debugging` to `launchOptions.args`
- `extension` waits for an `activated` service worker (Chrome drops early actions) and fails a test whose worker turns `redundant`
- `launched` forwards `viewport`, `deviceScaleFactor`, `colorScheme`, `locale`, `timezoneId`, and `contextOptions` from project `use`
- Suites extend these fixtures with routed pages, stubs, and settings writes, each released in its fixture

## [07]-[MEDIA]

`*.media.ts` files register one test over the built extension per scene and per promo tile, each writing a PNG to project `media`'s `outputDir`, and each scene holds these fields:

| [INDEX] | [FIELD]       | [USE]                                                          |
| :-----: | :------------ | :------------------------------------------------------------- |
|  [01]   | `name`        | File `screenshot-<n>-<name>.png`                               |
|  [02]   | `url`, `body` | Page address, `body` routed there as HTML when given           |
|  [03]   | `colorScheme` | `page.emulateMedia` for one scene                              |
|  [04]   | `shows`       | Role the extension action reveals, pressed and awaited visible |
|  [05]   | `after`       | Step over `page`, `extension`, and `open` before capture       |

- Viewports take 1280 by 800 divided by `deviceScaleFactor`, and `screenshot({ scale: 'device' })` writes 1280 by 800 pixels
- Captures wait for transitions of the `shows` element to end, pause its animations, then wait for fonts and images
- Promo tiles (`small-promo-tile` 440x280, `marquee-promo-tile` 1400x560) resolve `__MSG_<key>__` via `default_locale` over brand color and mark
- Scene bodies load fonts from a local file served at a routed origin (`https://files.test/<path>`)

## [08]-[WEBDRIVER]

`selenium-webdriver` drives a stable Firefox, as Playwright and Vitest browser providers launch a Firefox build that differs from it in the CSS it supports:

```ts
const drawn = Effect.fnUntraced(function* ({ viewer, path, width, read, expected }: (typeof cases)[number]) {
    const [site, { driver, viewed }] = yield* Effect.all([Site, Session]);
    yield* Effect.promise(() => driver.get('about:blank'));
    yield* Effect.promise(() => viewed.setViewport(width, HEIGHT));
    yield* Effect.promise(() => driver.get(new URL(path, site[viewer]).href));
    const seen = yield* Effect.promise(() => driver.executeScript(read)).pipe(Effect.repeat({ until: (value) => isDeepStrictEqual(value, expected), schedule: Schedule.upTo(Schedule.spaced('50 millis'), { duration: '10 seconds' }) }));
    assert.deepStrictEqual(seen, expected);
});
```

Suites run `drawn` per row, `Site` mapping each viewer to an origin and `Session` holding the driver and its BiDi browsing context:
- Suites are Vitest `node` projects building the product they load before a run
- `new Builder().disableEnvironmentOverrides()` over `firefox.Options` (`-headless`, `enableBidi()`) starts one session per `layer` block
- Selenium Manager finds an installed Firefox and `geckodriver`, and downloads the stable release of each a machine lacks
- Rows filter Chromium suite `cases` (`viewer`, `path`, `width`, `read`, `expected`) to `gecko: true` where Gecko renders differently
- Viewports take BiDi `browsingContext.setViewport` at the case's width by 900, as a Firefox window stops at 500px wide
- Loads through `about:blank` start each case in a new document, and `executeScript(read)` repeats until it equals `expected`
- Signed-in rows load through a proxy on port 0 that sets the user's request headers, as WebDriver sets no request header
