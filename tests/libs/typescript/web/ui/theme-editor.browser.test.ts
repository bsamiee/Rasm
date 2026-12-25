import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { ThemeDocument } from '@rasm/web-ui/appearance/theme-document';
import { ThemeEditor } from '@rasm/web-ui/appearance/theme-editor';
import { Effect, Option, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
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
            h.output(Option.match(saved, { onNone: () => '', onSome: (document) => document.toText() })),
        ),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'draws a theme as it is edited, takes a step back, and hands over the theme with what its reader stated alone',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('div');
        yield* BrowserHost.mountEffect(Settings, {}, container, { head: false });
        const corner = () => getComputedStyle(page.getByText('Sample').element()).borderRadius;
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);

        yield* Effect.promise(() => userEvent.selectOptions(page.getByLabelText('Based on'), 'Paper'));
        yield* Effect.promise(() => expect.poll(corner).toBe('4px'));
        yield* Effect.promise(() => page.getByLabelText('Menus', { exact: true }).fill('1'));
        yield* Effect.promise(() => expect.poll(corner).toBe('16px'));
        yield* Effect.promise(() => page.getByRole('button', { name: 'Undo' }).click());
        yield* Effect.promise(() => expect.poll(corner).toBe('4px'));
        yield* Effect.promise(() => page.getByLabelText('Name', { exact: true }).fill('Night ink'));
        yield* Effect.promise(() => page.getByRole('button', { name: 'Save theme' }).click());

        yield* Effect.promise(() => expect.element(page.getByRole('status')).not.toBeEmptyDOMElement());
        assert.deepStrictEqual(ThemeDocument.parse(page.getByRole('status').element().textContent), ThemeDocument.parse(ThemeDocument.make({ id: 'ink', name: 'Night ink', parent: 'paper', rules: {} }).toText()));
    }),
);

it.live(
    'says which font a device lacks, and falls back to the site once its field is emptied',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('div');
        yield* BrowserHost.mountEffect(Settings, {}, container, { head: false });
        const field = page.getByLabelText('Text', { exact: true });
        const typeFamilies = (families: string) =>
            Effect.promise(async () => {
                await field.fill(families);
                await userEvent.keyboard('{Tab}');
            });

        yield* typeFamilies('No Such Family, monospace');
        yield* Effect.promise(() => expect.element(page.getByText(/^Not found on this device: No Such Family/v)).toBeVisible());
        yield* Effect.promise(() => expect.element(field).toHaveAccessibleDescription(/No Such Family/v));

        yield* typeFamilies('');
        yield* Effect.promise(() => expect.element(field).toHaveValue('system-ui, sans-serif'));
        yield* Effect.promise(() => expect.element(page.getByText(/^Not found on this device/v)).not.toBeInTheDocument());
        assert.isNull(container.querySelector('[role=alert]'));
    }),
);

it.live(
    'offers the fonts a browser lists, and says when it refuses',
    Effect.fnUntraced(function* () {
        const query = vi.fn<NonNullable<typeof globalThis.queryLocalFonts>>().mockResolvedValue([{ family: 'Inter' }, { family: 'Inter' }, { family: 'Vazirmatn' }]);
        vi.stubGlobal('queryLocalFonts', query);
        yield* Effect.addFinalizer(() => Effect.sync(() => vi.unstubAllGlobals()));
        const list = page.getByRole('button', { name: 'List installed fonts' });

        const container = yield* attachElement('div');
        yield* BrowserHost.mountEffect(Settings, {}, container, { head: false });
        yield* Effect.promise(() => list.click());
        yield* Effect.promise(() => expect.poll(() => [...container.querySelectorAll('datalist option')].map((option) => option.getAttribute('value'))).toEqual(['Inter', 'Vazirmatn']));
        yield* Effect.promise(() => expect.element(list).not.toBeInTheDocument());

        query.mockRejectedValueOnce(new DOMException('Refused', 'NotAllowedError'));
        const refused = yield* attachElement('div');
        yield* BrowserHost.mountEffect(Settings, {}, refused, { head: false, key: 'refused' });
        yield* Effect.promise(() => list.click());
        yield* Effect.promise(() => expect.element(page.getByText(/^The browser did not share the installed fonts/v)).toBeVisible());
    }),
);
