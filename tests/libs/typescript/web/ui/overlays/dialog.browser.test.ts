import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { HeadingLevel } from '@rasm/web-ui/heading-level';
import { InputSelect } from '@rasm/web-ui/input/select';
import { Localized } from '@rasm/web-ui/localized';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { OverlayDrawer } from '@rasm/web-ui/overlays/drawer';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { type Locator, page, userEvent } from 'vitest/browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Requested: { open: Schema.Boolean, reason: Schema.String } });

const Props = Schema.Struct({
    kind: Schema.Literals(['dialog', 'drawer']),
    locale: Schema.optional(Schema.String),
    placement: Schema.optional(Schema.Literals(['center', 'top', 'full'])),
    narrow: Schema.optional(Schema.Literals(['bottom', 'full'])),
    side: Schema.optional(Schema.Literals(['start', 'end', 'top', 'bottom'])),
    alert: Schema.optional(Schema.Boolean),
    lines: Schema.optional(Schema.Int),
    hasFooter: Schema.optional(Schema.Boolean),
    sizes: Schema.optional(Schema.Array(Schema.String)),
});

// --- [FIXTURES] ------------------------------------------------------------------------

const Region = Html.component({ name: 'Region', props: Props, model: Schema.Array(Schema.String), message: Message, reads: Localized.reads }).make({
    init: () => [],
    update: ($, { open, reason }) => $.set([...$.model, `${open ? 'open' : 'close'} ${reason}`]),
    view: (h, requests) => {
        const { kind, side, placement, narrow, alert, lines = 1, hasFooter = true, sizes } = h.props;
        const shared = {
            title: 'Export drawing',
            description: 'Choose output format',
            trigger: h.button.children('Open export'),
            onOpen: (open: boolean, reason: string) => Message.Requested({ open, reason }),
            children: () =>
                sizes === undefined
                    ? h.section.attr('aria-label', 'Formats').children(Array.from({ length: lines }, (_, line) => h.p.key(`${line}`).children(`Format ${line}`)))
                    : InputSelect(h, { key: 'size', label: 'Size', value: sizes[0] ?? '', options: sizes.map((size) => ({ value: size, label: size })), onCommit: (size) => Message.Requested({ open: true, reason: size }) }),
            alert,
            footer: hasFooter ? () => h.button.attr('type', 'button').children('Export') : undefined,
        };
        return h.div.children(h.output.attr('aria-label', 'Requests').children(requests.join(', ')), kind === 'dialog' ? OverlayDialog(h, { ...shared, placement, narrow }) : OverlayDrawer(h, { ...shared, side }));
    },
});

const Page = Html.component({ name: 'Page', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => Localized(h, { props: { locale: new Intl.Locale(h.props.locale ?? 'en') }, view: (region) => h.main.attrs(region).children(HeadingLevel(h, { view: ({ heading }) => h.section.children(heading.children('Drawing'), Region(h, { props: h.props })) })) }),
});

const openPopup = Effect.fnUntraced(function* ({ width = 900, ...props }: typeof Props.Type & { readonly width?: number }) {
    yield* Effect.promise(() => page.viewport(width, 600));
    const container = yield* attachElement('div');
    yield* BrowserHost.mountEffect(Page, props, container, { head: false });
    yield* Effect.promise(() => page.getByRole('button', { name: 'Open export' }).click());
    return container;
});

const measure = Effect.fnUntraced(function* (locator: Locator) {
    const element = yield* Effect.promise(() => locator.findElement());
    yield* Effect.promise(() => vi.waitUntil(() => !element.matches('[data-starting-style]')));
    yield* animationsOf(element).settle;
    return element.getBoundingClientRect();
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'lets keys scroll the text of a $kind too long for it',
    Effect.fnUntraced(function* ({ kind }) {
        yield* openPopup({ kind, lines: 80 });
        const body = page.getByRole('dialog').getByRole('group', { name: 'Export drawing' });
        yield* Effect.promise(() => expect.element(body).toHaveAttribute('tabindex', '0'));
        yield* Effect.sync(() => body.element().querySelector('p')?.closest<HTMLElement>('[tabindex]')?.focus());
        yield* Effect.promise(() => userEvent.keyboard('{End}'));
        yield* Effect.promise(() => expect.poll(() => body.element().scrollTop).toBeGreaterThan(100));
    }),
);

it.live(
    'waits with a text too long for a dialog until the browser draws it, where a stylesheet still loads',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(900, 600));
        const container = yield* attachElement('div');
        yield* BrowserHost.mountEffect(Page, { kind: 'dialog', lines: 80 }, container, { head: false });
        const button = yield* Effect.fromNullishOr(container.querySelector('button'));
        const reports = vi.fn<(event: ErrorEvent) => void>();
        const signal = yield* Effect.abortSignal;
        globalThis.addEventListener('error', reports, { signal });
        const chained = Array.from({ length: 60 }).reduce<string>((next) => URL.createObjectURL(new Blob([next === '' ? '' : `@import url('${next}');`], { type: 'text/css' })), '');
        const link = Object.assign(document.createElement('link'), { rel: 'stylesheet', href: chained });
        yield* Effect.addFinalizer(() => Effect.sync(() => link.remove()));
        yield* Effect.callback<void>((resume) => {
            link.addEventListener('load', () => resume(Effect.void), { once: true });
            document.head.append(link);
            button.click();
        });
        yield* Effect.promise(() => expect.element(page.getByRole('dialog').getByRole('group', { name: 'Export drawing' })).toHaveAttribute('tabindex', '0'));

        expect(reports).not.toHaveBeenCalled();
    }),
);

it.live.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'scrolls the text of a $kind without a footer to its lower edge, and keeps the space under the last line inside the scroll',
    Effect.fnUntraced(function* ({ kind }) {
        yield* openPopup({ kind, lines: 80, hasFooter: false });
        const popup = page.getByRole('dialog');
        const { bottom } = yield* measure(popup);
        const body = popup.getByRole('group', { name: 'Export drawing' }).element();
        body.scrollTo(0, body.scrollHeight);
        assert.closeTo(body.getBoundingClientRect().bottom, bottom, 2);
        assert.isAbove(bottom - popup.getByText('Format 79').element().getBoundingClientRect().bottom, 16);
    }),
);

it.live(
    'opens a list inside a drawer in its own place, and picks from it by one press while it still arrives',
    Effect.fnUntraced(function* () {
        const container = yield* openPopup({ kind: 'drawer', side: 'end', sizes: ['A4', 'A3'] });
        yield* measure(page.getByRole('dialog'));
        yield* attachElement('style', { textContent: ':root { --motion-spatial: 600s linear }' });
        yield* Effect.promise(() => userEvent.click(page.getByRole('combobox', { name: 'Size' })));
        const option = page.getByRole('option', { name: 'A3' });
        const list = (yield* Effect.promise(() => option.findElement())).closest('.part-popup');
        assert.strictEqual(list?.getBoundingClientRect().left, list?.closest('.part-positioner')?.getBoundingClientRect().left);
        yield* Effect.promise(() => userEvent.click(option, { force: true }));
        yield* Effect.promise(() => expect.poll(() => container.querySelector('output')?.textContent).toBe('open trigger-press, open A3'));
    }),
);

it.live.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'adds no stop of the Tab key to a $kind whose text fits',
    Effect.fnUntraced(function* ({ kind }) {
        const container = yield* openPopup({ kind });
        yield* Effect.promise(() => expect.element(page.getByText('Format 0')).toBeVisible());
        yield* Effect.sleep('100 millis');

        expect(container.querySelector('.part-overlay-body[tabindex]')).toBeNull();
    }),
);

it.live.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'opens a $kind by its own trigger, titles it one level below the region it stands in, and gives focus back once it closes',
    Effect.fnUntraced(function* (props) {
        const container = yield* openPopup(props);
        const popup = page.getByRole('dialog', { name: 'Export drawing' });
        yield* Effect.promise(() => expect.element(popup).toBeVisible());
        yield* Effect.promise(() => expect.element(popup).toHaveAccessibleDescription('Choose output format'));
        yield* Effect.promise(() => expect.element(popup.getByRole('heading', { level: 3 })).toHaveTextContent('Export drawing'));
        yield* measure(popup);
        const findings = yield* Effect.promise(() => scanAccessibility(container));
        assert.deepStrictEqual(
            findings.filter(({ rule, outcome }) => rule !== 'aria-hidden-focus' || outcome !== 'incomplete'),
            [],
        );
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(popup).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Open export' })).toHaveFocus());
        yield* Effect.promise(() => expect.element(page.getByLabelText('Requests')).toHaveTextContent('open trigger-press, close escape-key'));
    }),
);

it.live.each([
    { layout: 'dialog in the middle', kind: 'dialog', width: 900, edges: { fillsWidth: false, fillsHeight: false } },
    { layout: 'full dialog', kind: 'dialog', placement: 'full', width: 900, edges: { fillsWidth: true, fillsHeight: true } },
    { layout: 'dialog that fills a phone', kind: 'dialog', narrow: 'full', width: 400, edges: { fillsWidth: true, fillsHeight: true } },
    { layout: 'dialog at the foot of a phone', kind: 'dialog', narrow: 'bottom', width: 400, edges: { fillsWidth: true, fillsHeight: false } },
    { layout: 'drawer from the bottom', kind: 'drawer', side: 'bottom', width: 900, edges: { fillsWidth: true, fillsHeight: false } },
    { layout: 'drawer from the end', kind: 'drawer', side: 'end', width: 900, edges: { fillsWidth: false, fillsHeight: true } },
] as const)(
    'keeps title and actions in sight over long content: $layout',
    Effect.fnUntraced(function* ({ width, edges, layout: _layout, ...props }) {
        yield* openPopup({ ...props, width, lines: 80 });
        const popup = yield* measure(page.getByRole('dialog', { name: 'Export drawing' }));
        const parts = yield* Effect.forEach([page.getByRole('heading', { name: 'Export drawing' }), page.getByRole('button', { name: 'Export', exact: true }), page.getByRole('button', { name: 'Close' })], measure);
        assert.deepStrictEqual({ fillsWidth: Math.round(popup.width) === width, fillsHeight: Math.round(popup.height) === 600 }, edges);
        assert.isTrue(popup.top >= 0 && popup.bottom <= 600.5, `${popup.top} to ${popup.bottom}`);
        assert.isTrue(parts.every(({ top, bottom, height }) => height > 0 && top >= popup.top && bottom <= popup.bottom + 0.5));
    }),
);

it.live(
    'selects the text of a drawer under a mouse, and leaves the drawer where it stands',
    Effect.fnUntraced(function* () {
        yield* openPopup({ kind: 'drawer', side: 'end' });
        const popup = page.getByRole('dialog', { name: 'Export drawing' });
        const { left } = yield* measure(popup);
        const text = popup.getByText('Choose output format');
        const { width } = text.element().getBoundingClientRect();
        yield* Effect.promise(() => userEvent.dragAndDrop(text, text, { sourcePosition: { x: 1, y: 8 }, targetPosition: { x: width - 1, y: 8 }, steps: 6 }));
        assert.include(getSelection()?.toString(), 'Choose output format');
        assert.strictEqual(popup.element().getBoundingClientRect().left, left);
        assert.strictEqual(page.getByLabelText('Requests').element().textContent, 'open trigger-press');
    }),
);

it.live.each([
    { locale: 'en', right: false },
    { locale: 'fa', right: true },
])(
    'stands a drawer at the start of the reader’s lines, and names its close button in $locale',
    Effect.fnUntraced(function* ({ locale, right }) {
        yield* openPopup({ kind: 'drawer', side: 'start', locale });
        const popup = yield* measure(page.getByRole('dialog', { name: 'Export drawing' }));
        assert.strictEqual(Math.round(right ? popup.right : popup.left), right ? 900 : 0);
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: Localized.text(new Intl.Locale(locale)).close })).toBeVisible());
    }),
);

it.live.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'leaves an alert to its answers, and a press beside the $kind changes nothing',
    Effect.fnUntraced(function* ({ kind }) {
        yield* openPopup({ kind, alert: true });
        const alert = page.getByRole('alertdialog', { name: 'Export drawing' });
        yield* measure(alert);
        yield* Effect.promise(() => userEvent.click(document.body, { position: { x: 5, y: 5 }, force: true }));
        yield* Effect.promise(() => expect.element(alert).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByLabelText('Requests')).toHaveTextContent('open trigger-press'));
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Close' })).not.toBeInTheDocument());
    }),
);

it.effect.each([{ kind: 'dialog' }, { kind: 'drawer' }] as const)(
    'adopts the server’s markup around a closed $kind',
    Effect.fnUntraced(function* (props) {
        const { adopted } = yield* Ssr.ssr(Page, props);
        assert.include(adopted, '/Page');
    }, Effect.provide(TestHost.layer())),
);
