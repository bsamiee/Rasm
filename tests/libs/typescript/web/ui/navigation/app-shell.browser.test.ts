import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Effect, Layer, MutableRef, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Route, Router, UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { AppShellCases } from '#/navigation/app-shell.cases';

// --- [TYPES] ---------------------------------------------------------------------------

const Page = Route.union({ First: Route.make('/'), Slow: Route.make('/slow') });

const Message = UiSchema.TaggedEnum({ Navigated: { page: Page }, Answered: {}, Hurried: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Album = Html.component({ name: 'Album', model: Schema.Struct({ page: Page, isWaiting: Schema.Boolean, isPatient: Schema.Boolean }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ page: Page.First(), isWaiting: false, isPatient: true }),
    subscriptions: ({ model }) => [Router.subscription(Page, model.page, (next) => Message.Navigated({ page: next })), model.isWaiting && Router.unsettled],
    update: { Navigated: ($, { page: next }) => $.evolve({ page: () => next, isWaiting: next._tag === 'Slow' }), Answered: ($) => $.evolve({ isWaiting: false }), Hurried: ($) => $.evolve({ isPatient: false }) },
    view: (h, { isPatient }) => AppShell(h, { path: 'own', loadingDelay: isPatient ? '1 hour' : '50 millis', header: h.a.attr('href', Page.Slow.href()).children('Slow'), main: [h.button.on('click', Message.Answered()).children('Answer'), h.button.on('click', Message.Hurried()).children('Hurry')] }),
});

const openShell = (state: keyof typeof AppShellCases, width = 900, height = 700) => openCase(AppShellCases[state], { width, height, tag: 'div' });

const openShellThen = Effect.fnUntraced(function* <A>(state: keyof typeof AppShellCases, act: () => A) {
    const { promise, resolve } = Promise.withResolvers<A>();
    const observer = yield* Effect.acquireRelease(
        Effect.sync(
            () =>
                new MutationObserver(() => {
                    (document.querySelector('[data-app-shell]') === null ? [] : [act]).forEach((first) => {
                        observer.disconnect();
                        resolve(first());
                    });
                }),
        ),
        (watching) => Effect.sync(() => watching.disconnect()),
    );
    observer.observe(document.body, { childList: true, subtree: true });
    yield* openShell(state, 400, 500);
    return yield* Effect.promise(() => promise);
});

const sheets = page.getByRole('navigation', { name: 'Sheets', includeHidden: true });

const trigger = page.getByRole('banner').getByRole('button', { name: 'Sheets' });

const click = (locator: ReturnType<typeof page.getByRole>) => Effect.promise(() => userEvent.click(locator));

const measures = (locator: ReturnType<typeof page.getByRole>, width: number) => Effect.promise(() => expect.poll(() => Math.round(locator.element().getBoundingClientRect().width)).toBe(width));

const isOverlay = () => sheets.element().matches(':popover-open');

const scan = (container: Element) => Effect.promise(() => scanAccessibility(container));

const main = page.getByRole('main');

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'stands a sidebar beside its page with room, and over it behind one button without',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* openShell('sidebar');
        yield* measures(sheets, 160);

        expect(isOverlay()).toBe(false);
        expect(yield* scan(container)).toStrictEqual([]);

        yield* Effect.promise(() => page.viewport(400, 700));
        yield* measures(sheets, 0);
        const sign = trigger.element().querySelector('svg');
        assert(sign !== null);

        expect(getComputedStyle(sign).fill).toBe('none');

        yield* click(trigger);
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(true));

        expect(yield* scan(sheets.element())).toStrictEqual([]);

        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(false));
        yield* click(trigger);
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(true));

        yield* Effect.promise(() => page.viewport(900, 700));
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(false));
        yield* measures(sheets, 160);
    }),
);

it.live(
    'closes a sidebar over the page once a link in it has led somewhere, and leaves the address of the page alone',
    Effect.fnUntraced(function* () {
        yield* openShell('sidebar', 400);
        const { href } = location;
        yield* click(trigger);
        yield* click(page.getByRole('link', { name: 'Sections', exact: true }));
        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'Sections' })).toBeVisible());
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(false));

        expect(location.href).toBe(href);
    }),
);

it.live(
    'folds a sidebar to its rail and away by one button, and falls to the rail where the whole of it has no room',
    Effect.fnUntraced(function* () {
        yield* openShell('folding');
        const isRail = () => {
            const { width } = sheets.element().getBoundingClientRect();
            return width > 30 && width < 80;
        };

        yield* measures(sheets, 160);
        yield* Effect.promise(() => page.viewport(420, 700));
        yield* Effect.promise(() => expect.poll(isRail).toBe(true));
        yield* click(trigger);
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(true));
        yield* Effect.promise(() => page.viewport(900, 700));
        yield* Effect.promise(() => expect.poll(isOverlay).toBe(false));
        yield* Effect.promise(() => expect.element(trigger).toHaveAttribute('aria-expanded', 'true'));
        yield* click(trigger);
        yield* Effect.promise(() => expect.poll(isRail).toBe(true));
        yield* click(trigger);
        yield* measures(sheets, 0);
        yield* click(trigger);
        yield* measures(sheets, 160);
    }),
);

it.live(
    'takes focus round the parts by F6, from a field too, and back to where each part held it',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openShell('sidebar');
        const note = page.getByRole('textbox', { name: 'Note' });
        yield* click(note);
        yield* keyboard('{F6}');
        yield* expectFocus(page.getByRole('contentinfo'));
        yield* keyboard('{F6}');
        yield* expectFocus(page.getByRole('banner'));
        yield* keyboard('{F6}');
        yield* expectFocus(sheets);
        yield* keyboard('{F6}');
        yield* expectFocus(note);
        yield* keyboard('{Shift>}{F6}{/Shift}');
        yield* expectFocus(sheets);
    }),
);

it.live(
    'skips to each part that stands in the page, with focus',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openShell('both');
        const skip = page.getByRole('link', { name: 'Skip to Facts' });
        yield* Effect.sync(() => skip.element().focus());
        yield* keyboard('{Enter}');
        yield* expectFocus(page.getByRole('navigation', { name: 'Facts' }));
        yield* Effect.promise(() => page.viewport(400, 700));
        yield* Effect.promise(() => expect.element(skip).not.toBeInTheDocument());
        const toMain = page.getByRole('link', { name: 'Skip to content' });
        yield* Effect.sync(() => toMain.element().focus());
        yield* keyboard('{Enter}');
        yield* expectFocus(main);
    }),
);

it.live(
    'stops a linked heading below the bar that stays, by the whole height of that bar, and follows a bar that grows with no loop of measures',
    Effect.fnUntraced(function* () {
        const signal = yield* Effect.abortSignal;
        const reportLoop = vi.fn<(event: ErrorEvent) => void>();
        globalThis.addEventListener('error', reportLoop, { signal });
        yield* openShell('pinned');
        const roof = page.getByRole('link', { name: 'Roof' });
        const bar = roof.element().closest('[data-pinned]');
        assert(bar instanceof HTMLElement);
        yield* click(roof);
        const heading = page.getByRole('heading', { name: 'Roof' });
        yield* Effect.promise(() => expect.element(heading).toHaveFocus());
        yield* Effect.promise(() => expect.poll(() => heading.element().getBoundingClientRect().top - bar.getBoundingClientRect().bottom).toBeGreaterThanOrEqual(-1));

        const measuresBar = () => expect.poll(() => Number.parseFloat(document.documentElement.style.scrollPaddingBlockStart) - bar.getBoundingClientRect().height).toBeCloseTo(0, 0);
        yield* Effect.promise(measuresBar);

        yield* Effect.promise(() => page.viewport(900, 2400));
        bar.style.paddingBlock = '40px';
        yield* Effect.promise(measuresBar);
        yield* Effect.promise(() => expect.poll(() => Math.round(sheets.element().getBoundingClientRect().height)).toBe(Math.round(2400 - bar.getBoundingClientRect().height)));

        expect(reportLoop).not.toHaveBeenCalled();
    }),
);

it.live(
    'keeps a bar at the end of a narrow page, lets it leave on the way down, and brings it back on the way up',
    Effect.fnUntraced(function* () {
        yield* Effect.sync(() => scrollTo({ top: 0, behavior: 'instant' }));
        yield* openShell('bar', 400, 500);
        const bottom = () => Math.round(sheets.element().getBoundingClientRect().bottom);
        yield* Effect.promise(() => expect.poll(bottom).toBe(500));

        expect(trigger.elements()).toStrictEqual([]);
        expect(yield* scan(sheets.element())).toStrictEqual([]);

        yield* Effect.sync(() => scrollTo({ top: 300, behavior: 'instant' }));
        yield* Effect.promise(() => expect.poll(() => Math.round(sheets.element().getBoundingClientRect().top)).toBeGreaterThanOrEqual(500));
        yield* Effect.sync(() => scrollTo({ top: 280, behavior: 'instant' }));
        yield* Effect.promise(() => expect.poll(bottom).toBe(500));
    }),
);

it.live(
    'keeps the bar of a page that opens halfway down, until a person has scrolled past the height of the bar',
    Effect.fnUntraced(function* () {
        const above = yield* attachElement('div');
        above.style.blockSize = '2000px';
        scrollTo({ top: 600, behavior: 'instant' });
        yield* openShell('bar', 400, 500);
        yield* Effect.promise(() => expect.element(sheets).toBeInTheDocument());
        yield* Effect.sync(() => scrollBy({ top: 5, behavior: 'instant' }));
        yield* Effect.promise(() => expect.poll(() => scrollY).toBe(605));
        yield* Effect.callback<void>((resume) => {
            requestAnimationFrame(() => {
                requestAnimationFrame(() => {
                    resume(Effect.void);
                });
            });
        });

        expect(sheets.element().matches('[data-away]')).toBe(false);

        yield* Effect.sync(() => scrollBy({ top: 200, behavior: 'instant' }));
        yield* Effect.promise(() => expect.poll(() => sheets.element().matches('[data-away]')).toBe(true));
    }),
);

it.live(
    'lets its bar leave by a scroll in the task the page first stands in',
    Effect.fnUntraced(function* () {
        const above = yield* attachElement('div');
        above.style.blockSize = '2000px';
        scrollTo({ top: 600, behavior: 'instant' });
        const isAway = yield* openShellThen('bar', () => {
            scrollBy({ top: 200, behavior: 'instant' });
            document.dispatchEvent(new Event('scroll'));
            return sheets.element().matches('[data-away]');
        });

        expect(isAway).toBe(true);
    }),
);

it.live(
    'follows a link of its own pages pressed in the task the page first stands in',
    Effect.fnUntraced(function* () {
        const isTaken = yield* openShellThen('bar', () => {
            const taken = MutableRef.make(false);
            document.addEventListener(
                'click',
                (event) => {
                    MutableRef.set(taken, event.defaultPrevented);
                    event.preventDefault();
                },
                { once: true },
            );
            page.getByRole('link', { name: 'Sections', exact: true })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
            return MutableRef.get(taken);
        });

        expect(isTaken).toBe(true);

        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'Sections' })).toBeVisible());
    }),
);

it.live(
    'keeps room for the bar that stays from the task the page first stands in',
    Effect.fnUntraced(function* () {
        const { padding, height } = yield* openShellThen('pinned', () => ({ padding: Number.parseFloat(document.documentElement.style.scrollPaddingBlockStart), height: document.querySelector('[data-pinned]')?.getBoundingClientRect().height ?? 0 }));

        expect(height).toBeGreaterThan(0);
        expect(padding).toBeCloseTo(height, 0);
    }),
);

it.live(
    'fills the window with the page, whose own part scrolls between the bars',
    Effect.fnUntraced(function* () {
        yield* openShell('filled', 400, 500);
        const { scrollHeight, clientHeight } = main.element();

        expect(scrollHeight).toBeGreaterThan(clientHeight);
        expect(Math.round(page.getByRole('contentinfo').element().getBoundingClientRect().bottom)).toBeLessThanOrEqual(500);
        expect(Math.round(sheets.element().getBoundingClientRect().top)).toBeGreaterThanOrEqual(Math.round(main.element().getBoundingClientRect().bottom));
    }),
);

it.live(
    'draws a line over a page that takes longer than the page now says, and takes it away once the page is there',
    Effect.fnUntraced(
        function* () {
            const container = yield* attachElement('div');
            yield* BrowserHost.mountEffect(Album, {}, container, { head: false });
            const line = page.getByRole('progressbar', { name: 'Loading page' });
            yield* click(page.getByRole('button', { name: 'Hurry' }));
            yield* click(page.getByRole('link', { name: 'Slow' }));
            yield* Effect.promise(() => expect.element(line).toBeInTheDocument());
            yield* click(page.getByRole('button', { name: 'Answer' }));

            yield* Effect.promise(() => expect.element(line).not.toBeInTheDocument());
        },
        Effect.provide(Layer.merge(Router.memory({ routes: Page }), AtomRegistry.layer)),
    ),
);
