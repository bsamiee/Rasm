# [UI]

## [01]-[EFFECT_UI_TIERS]

Each tier tests what the tier above it skips, and the first that reaches a fault holds its test:

| [INDEX] | [TIER] | [MODULES]                                | [VERIFIES]                                             |
| :-----: | :----- | :--------------------------------------- | :----------------------------------------------------- |
|  [01]   | Pure   | `Story` (`make`, `check`, `explore`)     | `init`, `update`, commands, headless parts, log replay |
|  [02]   | View   | `Scene`, `Locator`                       | Rendered element trees, props, children, fallbacks     |
|  [03]   | Full   | `Play`, `TestHost`, `Steps`, `TestQuery` | Mounted runtime, effects, async queries, error bounds  |
|  [04]   | Cases  | `Case.make(component, cases)`            | Reusable scenarios shared with DevTools Workbench      |

State rules take `Story`, and a user step takes `HtmlPlay` over `TestHost`, both in Node:

```ts
import { it } from '@effect/vitest';
import { Effect, Number, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Story, TestHost } from 'effect/ui/testing';

const Change = UiSchema.TaggedEnum({ Added: {}, Removed: {} });

const Quantity = Html.component({
    name: 'Quantity',
    props: Schema.Struct({ maximum: Schema.Natural }),
    model: Schema.Struct({ count: Schema.Natural }),
    message: Change,
}).make({
    init: ($) => $.set({ count: 0 }),
    update: ($, message) =>
        $.set({
            count: Number.clamp($.model.count + Change.match(message, { Added: () => 1, Removed: () => -1 }), { minimum: 0, maximum: $.props.maximum }),
        }),
    view: (h, { count }) =>
        h.div(h.button.on('click', Change.Removed()).children('Remove'), h.output(`${count}`), h.button.on('click', Change.Added()).children('Add')),
});

it.effect('keeps its count within bounds', () =>
    Story.check(Quantity, { maximum: 2 }, { invariant: ({ model, props }) => model.count <= props.maximum }),
);

it.effect(
    'counts a press',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Quantity, { maximum: 2 });
        yield* play.click(HtmlLocator.role('button', { name: 'Add' }));
        yield* play.expect(HtmlLocator.role('status')).toHaveText('1');
    }, Effect.provide(TestHost.layer())),
);
```

- `Story.check` draws messages from their schema, and `Story.explore` visits every state within `depth` of given messages
- `Story.fromLog` replays a recorded `MessageLog` and reports where it diverges
- `TestHost.settle` drains commands and queries, and `setVisible` and `setOnline` change what queries see
- `TestHost.expectProblem` and `expectFailure` claim an expected error, which otherwise fails its test
- `TestHost.stub(feature)` stands in for a capability, and `TestQuery.fetches` lists reads a tree started
- `Case.make` records in `*.cases.ts` feed `Play.fromCase`, `HtmlPlay.fromCase`, `BrowserCase.mount`, and a DevTools workbench

## [02]-[HTML_AND_SSR]

`effect/ui/html/testing` adds HTML views, server rendering, and doubles of browser APIs:
- `HtmlScene` renders one view without a runtime and takes messages and child events as steps
- `HtmlPlay` dispatches the events a browser derives from one step (`click`, `type`, `keydown`, `submit`)
- `HtmlLocator` finds by `role`, `label`, and `placeholder`, and reads live state (`dialogState`, `popoverState`, `value`, `checked`)
- `Ssr.ssr(component, props)` renders on a server, hydrates, and compares the trees
- `TestAnimationFrames`, `TestFiles`, `TestImages`, `TestMediaQueries`, and `TestGlobalEvents` hold each browser API until a test fires it
- `html-validate` reads markup of `HtmlServer.renderToHtml`

## [03]-[TERMINAL_UI]

`@effect/ui-opentui/testing` runs terminal components in Node:
- `OpenTuiPlay` scripts keys and text over `TestHost`, with `TestOpenTuiEvents` in place of the native library
- `OpenTuiTest` mounts on OpenTUI's test renderer for layout and cell output

## [04]-[VITEST_BROWSER]

Browser mode covers layout, focus, popovers, and accessibility in Chromium, and one shared browser preset sets each row:

| [INDEX] | [OPTION]                | [VALUE]                                        | [EFFECT]                                         |
| :-----: | :---------------------- | :--------------------------------------------- | :----------------------------------------------- |
|  [01]   | `provider`              | `playwright()` of `@vitest/browser-playwright` | Chromium driven by Playwright                    |
|  [02]   | `headless`, `instances` | `true`, `[{ browser: 'chromium' }]`            | One headless Chromium per project                |
|  [03]   | `locators.errorFormat`  | `'aria'`                                       | Accessibility tree printed when a locator misses |
|  [04]   | `trace`                 | `{ mode: 'retain-on-failure', tracesDir }`     | Playwright trace of each failed test             |
|  [05]   | `screenshotDirectory`   | `<artifacts>/screenshots`                      | Failure screenshots outside source folders       |

- Vitest `traceView` defaults to `'failure-only'` with `ariaSnapshot: true`, recording DOM and ARIA snapshots of failed tests unconfigured
- Components mount through `BrowserHost.mount`, `HtmlHydrate.hydrate`, or `BrowserCase.mount`
- `getByRole(role, { name })` finds an element as a screen reader does, and `userEvent` of `vitest/browser` sends trusted input
- `axe-core` scans the mounted root against WCAG 2.2 AA

## [05]-[PLAYWRIGHT]

End-to-end suites run a built app or extension, with `trace: 'retain-on-failure'` as evidence of a failed run:

```ts
import { test } from '@playwright/test';
import { Effect } from 'effect';

const appTest = test.extend<{ readonly resetState: void }, { readonly server: Effect.Success<typeof startServer> }>({
    server: [
        ({}, use) => Effect.runPromise(Effect.scoped(Effect.flatMap(startServer, (server) => Effect.promise(() => use(server))))),
        { scope: 'worker' },
    ],
    baseURL: ({ server }, use) => use(server.origin),
    resetState: [({ server }, use) => Effect.runPromise(server.reset).then(use), { auto: true }],
});
```

`startServer` is a scoped Effect that returns `origin` and a `reset` Effect:
- One server per worker listens on port 0, and `baseURL` from its origin keeps `page.goto('/')` and `request` relative
- `mergeTests` joins fixtures of separate modules
- `@axe-core/playwright` runs once landmarks render, its `{ id, targets }` pairs compared against `[]`
- Extensions run in `channel: 'chromium'` without `--disable-extensions` and with `--enable-unsafe-extension-debugging`
- CDP `Extensions.loadUnpacked` loads an unpacked extension, which is ready once its service worker is `activated`
