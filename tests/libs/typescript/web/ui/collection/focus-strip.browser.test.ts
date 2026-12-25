import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const layout = FocusStrip.Layout.make({ heroWidth: 160, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode: 'spatial-anchor', slots: 3 });
const tab = (id: string) => page.getByRole('option', { name: `Tab ${id}` });

const Strip = FocusStrip.of(Schema.String);

const OpenTabs = Html.component({ name: 'OpenTabs', props: Schema.Struct({ locale: Schema.String, orientation: Schema.Literals(['horizontal', 'vertical']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        LocaleProvider(h, {
            props: { locale: new Intl.Locale(h.props.locale) },
            view: (locale) =>
                h.div
                    .attrs(locale)
                    .children(
                        Strip(h, {
                            props: { items: ['A', 'B', 'C', 'D', 'E'].map((id) => ({ id, value: id, label: `Tab ${id}` })), label: 'Open tabs', layout, orientation: h.props.orientation },
                            view: (p) =>
                                h.div
                                    .style({ display: 'flex', alignItems: 'center', gap: '8px' })
                                    .children(
                                        p.overflowStart(h.button).children('‹'),
                                        h.div.style({ display: 'grid', inlineSize: '640px', blockSize: '180px', flexShrink: '0' }).children(p.root(h.div).children(p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(h.div.style({ width: `${layout.heroWidth}px`, height: '40px' }).children(entry.label))))),
                                        p.overflowEnd(h.button).children('›'),
                                    ),
                        }),
                    ),
        }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { locale: 'en', orientation: 'horizontal', overflow: 'Next items', next: 'ArrowRight', edge: 'left', order: ['A', 'B', 'C'] },
    { locale: 'fa', orientation: 'horizontal', overflow: 'موارد بعدی', next: 'ArrowLeft', edge: 'left', order: ['C', 'B', 'A'] },
    { locale: 'fa', orientation: 'vertical', overflow: 'موارد بعدی', next: 'ArrowDown', edge: 'top', order: ['A', 'B', 'C'] },
] as const)(
    'lays a $orientation $locale strip out as $order by its $edge edge and selects the second tab on $next',
    Effect.fnUntraced(function* ({ locale, orientation, overflow, next, edge, order }) {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(OpenTabs, { locale, orientation }, container, { head: false });
        yield* Effect.promise(() => expect.poll(() => ['A', 'B', 'C'].toSorted((one, other) => tab(one).element().getBoundingClientRect()[edge] - tab(other).element().getBoundingClientRect()[edge])).toStrictEqual(order));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([{ rule: 'label-content-name-mismatch', outcome: 'incomplete', target: `button[aria-label="${overflow}"]`, reasons: ['Unable to determine if the visible text is part of the accessible name'] }]);

        yield* Effect.promise(() => userEvent.click(tab('A')));
        yield* Effect.promise(() => userEvent.keyboard(`{${next}}`));
        yield* Effect.promise(() => expect.element(tab('B')).toHaveAttribute('aria-selected', 'true'));
        yield* Effect.promise(() => expect.element(tab('A')).toHaveAttribute('aria-selected', 'false'));
    }),
);

it.effect(
    'draws the selected tab widest and moves the window toward the overflow button pressed',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(OpenTabs, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
        const width = (id: string) => tab(id).element().getBoundingClientRect().width;
        yield* Effect.promise(() => expect.poll(() => width('B') / width('A')).toBeCloseTo(layout.neighborScale, 2));

        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next items' })));
        yield* Effect.promise(() => expect.element(tab('D')).toBeVisible());
        yield* Effect.promise(() => expect.element(tab('A')).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Previous items' })).toBeEnabled());
    }),
);

it.effect(
    'selects the tab under a pointer that travels, and none that a key slides under one at rest',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(OpenTabs, { locale: 'en', orientation: 'horizontal' }, container, { head: false });
        const chosen = (id: string) => Effect.promise(() => expect.element(tab(id)).toHaveAttribute('aria-selected', 'true'));
        yield* Effect.promise(() => userEvent.click(tab('A')));
        yield* chosen('A');
        const { left, top } = tab('C').element().getBoundingClientRect();
        yield* Effect.promise(() => userEvent.pointer([{ coords: { x: left + 20, y: top + 10 } }, { coords: { x: left + 24, y: top + 10 } }]));
        yield* chosen('C');
        yield* Effect.promise(() => userEvent.keyboard('{Home}{ArrowRight}'));
        yield* chosen('B');
        yield* Effect.promise(() => userEvent.pointer({ coords: { x: left + 25, y: top + 10 } }));
        yield* chosen('B');
        yield* Effect.promise(() => userEvent.pointer({ coords: { x: left + 40, y: top + 10 } }));
        yield* chosen('C');
    }),
);
