import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Choice } from '@rasm/web-ui/form/choice';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = [
    { value: { id: 4, finish: 'matt' }, label: 'Limestone', description: 'Honed matte finish' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

const Material = Schema.Struct({ id: Schema.Int, finish: Schema.String });

const MaterialChoice = Choice.of(Material);

const Message = UiSchema.TaggedEnum({ Changed: { value: Material } });

const MaterialForm = Html.component({ name: 'MaterialForm', props: Schema.Struct({ control: Schema.Literals(['radios', 'select']) }), model: Schema.Struct({ value: Schema.NullOr(Material) }), message: Message }).make({
    init: () => ({ value: null }),
    update: { Changed: ($, { value }) => $.evolve({ value }) },
    view: (h, { value }) => MaterialChoice(h, { props: { label: 'Material', description: 'Choose surface finish', required: true, control: h.props.control, options, value, errors: value === null ? ['Selection required'] : [] }, onEmit: { Changed: (event) => Message.Changed(event) } }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'checks the radio clicked and stays accessible before and after',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(MaterialForm, { control: 'radios' }, container, { head: false });

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([{ rule: 'label-content-name-mismatch', outcome: 'incomplete', target: 'button:nth-child(2)', reasons: ['Text inside the element may be value text rather than a label'] }]);

        const limestone = page.getByRole('radio', { name: 'Limestone' });
        const steel = page.getByRole('radio', { name: 'Steel' });
        yield* Effect.promise(() => userEvent.click(limestone));
        yield* Effect.promise(() => expect.element(limestone).toBeChecked());
        yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
        yield* Effect.promise(() => expect.element(steel).toBeChecked());
        yield* Effect.promise(() => expect.element(limestone).not.toBeChecked());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([{ rule: 'label-content-name-mismatch', outcome: 'incomplete', target: 'button[data-unchecked=""]:nth-child(2)', reasons: ['Text inside the element may be value text rather than a label'] }]);
    }),
);

it.live(
    'clears its error once an option is chosen and stays accessible closed, open and answered',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(MaterialForm, { control: 'select' }, container, { head: false });
        const combobox = page.getByRole('combobox', { name: 'Material' });
        yield* Effect.promise(() => expect.element(combobox).toBeInvalid());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => userEvent.click(combobox));
        yield* Effect.promise(() => expect.element(page.getByRole('option', { name: 'Limestone' })).toHaveAccessibleDescription('Honed matte finish'));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Steel' })));
        yield* Effect.promise(() => expect.element(combobox).toHaveAttribute('aria-expanded', 'false'));
        yield* Effect.promise(() => expect.element(combobox).toBeValid());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect.each(['radios', 'select'] as const)(
    'server-renders %s as valid HTML that hydrates without being replaced',
    Effect.fnUntraced(function* (control) {
        const { html, adopted } = yield* Ssr.ssr(MaterialForm, { control });
        yield* validateHtml(`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Material</title></head><body>${html}</body></html>`);

        assert.include(adopted, '/MaterialForm');
    }, Effect.provide(TestHost.layer())),
);
