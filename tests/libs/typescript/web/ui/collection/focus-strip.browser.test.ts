import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Messages } from '@rasm/web-ui/messages';
import { Effect, Option, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIP_ITEMS = ['A', 'B', 'C', 'D', 'E'].map((id) => ({ id, value: id, label: `Tab ${id}` }));

const STRIP_LAYOUT = FocusStrip.Layout.make({ heroWidth: 160, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode: 'spatial-anchor', slots: 3 });

// --- [MODELS] --------------------------------------------------------------------------

const Strip = FocusStrip.of(Schema.String);

const StripHost = Html.component({ name: 'StripHost', props: Schema.Struct({ locale: Schema.String, orientation: Schema.Literals(['horizontal', 'vertical']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale, orientation } = h.props;
        const horizontal = orientation === 'horizontal';
        return Messages.Locale(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (localeAttrs) =>
                h.div
                    .attrs(localeAttrs)
                    .children(
                        Strip(h, {
                            props: { items: STRIP_ITEMS, label: 'Open tabs', layout: STRIP_LAYOUT, orientation },
                            view: (p) =>
                                h.div
                                    .style({ display: 'flex', alignItems: 'center', gap: '8px' })
                                    .children(
                                        p.overflowStart(h.button).children('Previous'),
                                        h.div
                                            .style(horizontal ? { display: 'grid', inlineSize: '640px', blockSize: '140px', flexShrink: '0' } : { display: 'grid', inlineSize: '240px', blockSize: '180px', flexShrink: '0' })
                                            .children(p.root(h.div).children(p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(h.div.style(horizontal ? { width: `${STRIP_LAYOUT.heroWidth}px`, height: '96px' } : { height: '40px' }).children(entry.label))))),
                                        p.overflowEnd(h.button).children('Next'),
                                    ),
                        }),
                    ),
        });
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const createMainContainer = Effect.acquireRelease(
    Effect.sync(() => {
        const main = document.createElement('main');
        document.body.append(main);
        return main;
    }),
    (main) =>
        Effect.sync(() => {
            main.remove();
        }),
);

const queryHtml = (root: ParentNode, selector: string) => Effect.fromOption(Option.fromNullishOr(root.querySelector(selector)).pipe(Option.filter((node): node is HTMLElement => node instanceof HTMLElement)));

const optionRect = (root: ParentNode, label: string) => {
    const node = root.querySelector(`[role="option"][aria-label="${label}"]`);
    return node instanceof HTMLElement ? node.getBoundingClientRect() : undefined;
};

const nextFrame = Effect.callback<void>((resume) => {
    const id = requestAnimationFrame(() => {
        resume(Effect.void);
    });
    return Effect.sync(() => {
        cancelAnimationFrame(id);
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'shifts spatial-anchor geometry and overflow counts',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* createMainContainer;
        yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
        const listbox = yield* queryHtml(container, '[data-focus-strip]');
        const startOverflow = yield* queryHtml(container, '[data-focus-strip-overflow="start"]');
        const endOverflow = yield* queryHtml(container, '[data-focus-strip-overflow="end"]');

        yield* Effect.promise(() =>
            expect
                .poll(() => {
                    const a = optionRect(container, 'Tab A');
                    const b = optionRect(container, 'Tab B');
                    const c = optionRect(container, 'Tab C');
                    return a !== undefined && b !== undefined && c !== undefined && a.width > b.width && a.left < b.left && b.left < c.left;
                })
                .toBe(true),
        );

        assert.strictEqual(listbox.dataset['overflowEnd'], '2');
        assert.isUndefined(listbox.dataset['overflowStart']);
        assert.isTrue(startOverflow.hasAttribute('disabled'));
        assert.isFalse(endOverflow.hasAttribute('disabled'));
        assert.strictEqual(endOverflow.dataset['count'], '2');

        yield* Effect.sync(() => {
            listbox.focus();
        });
        yield* Effect.promise(() => userEvent.keyboard('{End}'));

        yield* Effect.promise(() => expect.poll(() => listbox.dataset['overflowStart']).toBe('2'));
        assert.isUndefined(listbox.dataset['overflowEnd']);
        assert.isFalse(startOverflow.hasAttribute('disabled'));
        assert.isTrue(endOverflow.hasAttribute('disabled'));

        yield* Effect.promise(() =>
            expect
                .poll(() => {
                    const c = optionRect(container, 'Tab C');
                    const d = optionRect(container, 'Tab D');
                    const e = optionRect(container, 'Tab E');
                    return c !== undefined && d !== undefined && e !== undefined && e.width > d.width && c.left < d.left && d.left < e.left;
                })
                .toBe(true),
        );

        yield* Accessibility.assert(container);

        yield* Effect.promise(() => userEvent.click(startOverflow));
        yield* Effect.promise(() => expect.poll(() => listbox.dataset['overflowStart'] === '1' && listbox.dataset['overflowEnd'] === '1').toBe(true));
        assert.strictEqual(container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected'), 'true');
    }, Effect.scoped),
);

it.live(
    'mirrors horizontal geometry in RTL locale',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* createMainContainer;
        yield* BrowserHost.mountEffect(StripHost, { locale: 'fa', orientation: 'horizontal' }, container, { head: false });
        const localeNode = yield* queryHtml(container, '[dir="rtl"]');
        const listbox = yield* queryHtml(container, '[data-focus-strip]');

        assert.strictEqual(localeNode.getAttribute('lang'), 'fa');
        yield* Effect.promise(() =>
            expect
                .poll(() => {
                    const a = optionRect(container, 'Tab A');
                    const b = optionRect(container, 'Tab B');
                    const c = optionRect(container, 'Tab C');
                    return a !== undefined && b !== undefined && c !== undefined && a.left > b.left && b.left > c.left;
                })
                .toBe(true),
        );

        yield* Effect.sync(() => {
            listbox.focus();
        });
        yield* Effect.promise(() => userEvent.keyboard('{ArrowLeft}'));
        yield* Effect.promise(() => expect.poll(() => container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected')).toBe('true'));
    }, Effect.scoped),
);

it.live(
    'arms pointer hover on move and locks on keyboard step',
    Effect.fnUntraced(function* () {
        const container = yield* createMainContainer;
        yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
        const listbox = yield* queryHtml(container, '[data-focus-strip]');
        const tabB = yield* queryHtml(container, '[role="option"][aria-label="Tab B"]');
        const tabC = yield* queryHtml(container, '[role="option"][aria-label="Tab C"]');

        yield* Effect.sync(() => {
            tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
            listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 20, clientY: 20, bubbles: true }));
        });
        yield* nextFrame;
        yield* Effect.sync(() => {
            listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 20, clientY: 20, bubbles: true }));
        });
        yield* nextFrame;
        yield* Effect.sync(() => {
            tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
        });
        assert.strictEqual(tabB.getAttribute('aria-selected'), 'false');

        yield* Effect.sync(() => {
            listbox.dispatchEvent(new PointerEvent('pointermove', { clientX: 38, clientY: 20, bubbles: true }));
        });
        yield* nextFrame;
        yield* Effect.sync(() => {
            tabB.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
        });
        yield* Effect.promise(() => expect.poll(() => tabB.getAttribute('aria-selected')).toBe('true'));

        yield* Effect.sync(() => {
            listbox.focus();
        });
        yield* Effect.promise(() => userEvent.keyboard('{ArrowLeft}'));
        yield* Effect.promise(() => expect.poll(() => tabB.getAttribute('aria-selected')).toBe('false'));

        yield* Effect.sync(() => {
            tabC.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false }));
        });
        yield* nextFrame;
        assert.strictEqual(tabC.getAttribute('aria-selected'), 'false');
    }, Effect.scoped),
);

it.live(
    'positions items vertically under vertical orientation',
    Effect.fnUntraced(function* () {
        const container = yield* createMainContainer;
        yield* BrowserHost.mountEffect(StripHost, { locale: 'en', orientation: 'vertical' }, container, { head: false });
        const listbox = yield* queryHtml(container, '[data-focus-strip][data-orientation="vertical"]');

        yield* Effect.promise(() =>
            expect
                .poll(() => {
                    const a = optionRect(container, 'Tab A');
                    const b = optionRect(container, 'Tab B');
                    const c = optionRect(container, 'Tab C');
                    return a !== undefined && b !== undefined && c !== undefined && a.top < b.top && b.top < c.top && Math.abs(a.left - b.left) <= 1;
                })
                .toBe(true),
        );

        yield* Effect.sync(() => {
            listbox.focus();
        });
        yield* Effect.promise(() => userEvent.keyboard('{ArrowDown}'));
        yield* Effect.promise(() => expect.poll(() => container.querySelector('[role="option"][aria-label="Tab B"]')?.getAttribute('aria-selected')).toBe('true'));
    }, Effect.scoped),
);
