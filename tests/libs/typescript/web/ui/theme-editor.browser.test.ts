import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { ThemeDocument } from '@rasm/web-ui/appearance/theme-document';
import { ThemeEditor } from '@rasm/web-ui/appearance/theme-editor';
import { Effect, Option, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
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
