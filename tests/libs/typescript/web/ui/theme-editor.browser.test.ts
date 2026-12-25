import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { ThemeDocument } from '@rasm/web-ui/appearance/theme-document';
import { ThemeEditor } from '@rasm/web-ui/appearance/theme-editor';
import { Effect, Option, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { type Locator, page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const paper = ThemeDocument.make({ id: 'paper', name: 'Paper', rules: { radius: { popup: 0.25 } } });

const ink = ThemeDocument.make({ id: 'ink', name: 'Ink', rules: {} });

const Settings = Html.component({ name: 'Settings', model: Schema.Option(ThemeDocument), message: ThemeEditor.events }).make({
    init: () => Option.none(),
    update: { Submitted: ($, { document }) => $.set(Option.some(document)) },
    view: (h, saved) =>
        h.main(
            ThemeEditor(h, { props: { value: ink, documents: [paper, ink] }, slots: { preview: h.p.attr('id', 'sample').style({ borderRadius: 'var(--radius-popup)' }).children('Sample') }, onEmit: { Submitted: (event) => event } }),
            h.output.attr('aria-label', 'Saved').children(Option.match(saved, { onNone: () => '', onSome: (document) => document.toText() })),
        ),
});

const press = (locator: Locator) => Effect.promise(() => locator.click());

const button = (name: string) => page.getByRole('button', { name, exact: true });

const option = (name: string) => page.getByRole('option', { name, exact: true });

const openSettings = Effect.fnUntraced(function* () {
    const container = yield* attachElement('div');
    yield* BrowserHost.mountEffect(Settings, {}, container, { head: false });
    return container;
});

const readSaved = Effect.gen(function* () {
    yield* press(button('Save theme'));
    const saved = page.getByLabelText('Saved', { exact: true });
    yield* Effect.promise(() => vi.waitUntil(() => saved.element().textContent !== ''));
    return yield* Effect.fromResult(ThemeDocument.parse(saved.element().textContent));
});

const stubLocalFonts = (query: NonNullable<typeof globalThis.queryLocalFonts>) =>
    Effect.acquireRelease(
        Effect.sync(() => vi.stubGlobal('queryLocalFonts', query)),
        () => Effect.sync(() => vi.unstubAllGlobals()),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'draws a theme as it is edited, takes a step back, and hands over the theme with what its reader stated alone',
    Effect.fnUntraced(function* () {
        const container = yield* openSettings();
        const expectCorner = (corner: string) => Effect.promise(() => expect.poll(() => getComputedStyle(page.getByText('Sample').element()).borderRadius).toBe(corner));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);

        yield* press(page.getByRole('combobox', { name: 'Based on' }));
        yield* press(option('Paper'));
        yield* expectCorner('4px');
        yield* Effect.promise(() => page.getByRole('slider', { name: 'Menus' }).fill('1'));
        yield* expectCorner('16px');
        yield* press(button('Undo'));
        yield* expectCorner('4px');
        yield* Effect.promise(() => page.getByRole('textbox', { name: 'Name', exact: true }).fill('Night ink'));

        assert.deepStrictEqual(yield* readSaved, ThemeDocument.make({ id: 'ink', name: 'Night ink', parent: 'paper', rules: {} }));
    }),
);

it.live(
    'opens a color whole in its popover, and holds one beyond sRGB',
    Effect.fnUntraced(function* () {
        yield* openSettings();
        yield* press(button('Accent'));
        const code = page.getByRole('textbox', { name: 'Color code' });
        const popover = page.getByRole('dialog', { name: 'Accent' });
        yield* Effect.promise(() => expect.element(popover).toBeVisible());
        assert.isAtMost(popover.element().scrollWidth, popover.element().clientWidth);
        yield* Effect.promise(() => code.fill('color(display-p3 1 0 0)'));
        yield* Effect.promise(() => userEvent.keyboard('{Enter}'));
        yield* Effect.promise(() => expect.element(code).toHaveValue('color(display-p3 1 0 0)'));
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(button('Reset Accent')).toBeVisible());

        assert.deepStrictEqual((yield* readSaved).rules, { color: { tones: { accent: 'color(display-p3 1 0 0)' } } });
    }),
);

it.live(
    'says which font a device lacks, and falls back to the site once a list of fonts is emptied',
    Effect.fnUntraced(function* () {
        const container = yield* openSettings();
        const note = page.getByText(/^Not found on this device: No Such Family/v);
        yield* press(page.getByRole('combobox', { name: 'Text' }));
        yield* Effect.promise(() => userEvent.keyboard('No Such Family'));
        yield* press(option('Create “No Such Family”'));
        yield* Effect.promise(() => expect.element(note).toBeVisible());

        const text = page.getByRole('group', { name: 'Fonts' });
        yield* Effect.forEach(['No Such Family', 'system-ui', 'sans-serif'], (family) => press(text.getByRole('button', { name: `Remove ${family}` }).first()));
        yield* Effect.promise(() => expect.element(button('Reset Text')).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(note).not.toBeInTheDocument());
        assert.isNull(container.querySelector('[role=alert]'));
    }),
);

it.live(
    'offers the fonts a browser lists',
    Effect.fnUntraced(function* () {
        yield* stubLocalFonts(() => Promise.resolve([{ family: 'Inter' }, { family: 'Inter' }, { family: 'Vazirmatn' }]));
        yield* openSettings();
        yield* press(button('List installed fonts'));
        yield* Effect.promise(() => expect.element(button('List installed fonts')).not.toBeInTheDocument());
        yield* press(page.getByRole('combobox', { name: 'Text' }));
        yield* Effect.promise(() => expect.poll(() => ['Inter', 'Vazirmatn'].map((name) => option(name).elements().length)).toEqual([1, 1]));
    }),
);

it.live(
    'says when a browser keeps its fonts to itself',
    Effect.fnUntraced(function* () {
        yield* stubLocalFonts(() => Promise.reject(new DOMException('Refused', 'NotAllowedError')));
        yield* openSettings();
        yield* press(button('List installed fonts'));
        yield* Effect.promise(() => expect.element(page.getByText(/^The browser did not share the installed fonts/v)).toBeVisible());
    }),
);
