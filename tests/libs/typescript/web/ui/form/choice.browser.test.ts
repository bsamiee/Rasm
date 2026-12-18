import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Choice } from '@rasm/web-ui/form/choice';
import { Effect, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlServer } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMESTONE_MATERIAL = { id: 4, finish: 'matt' } as const;

const MATERIAL_OPTIONS = [
    { value: LIMESTONE_MATERIAL, label: 'Limestone', description: 'Honed matte finish' },
    { value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: true },
    { value: { id: 9, finish: 'brushed' }, label: 'Steel' },
] as const;

const DOCUMENT_SHELL = '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Choice Browser Suite</title></head><body><!--app-html--></body></html>';

// --- [MODELS] --------------------------------------------------------------------------

const MaterialValue = Schema.Struct({ id: Schema.Int, finish: Schema.String });

const MaterialChoice = Choice.of(MaterialValue);

const RadioMessage = UiSchema.TaggedEnum({ ChangedRadio: { value: MaterialValue } });

const SelectMessage = UiSchema.TaggedEnum({ ChangedSelect: { value: MaterialValue } });

const RadioSurface = Html.component({ name: 'RadioSurface', model: Schema.Struct({ radioMaterial: Schema.NullOr(MaterialValue) }), message: RadioMessage }).make({
    init: () => ({ radioMaterial: LIMESTONE_MATERIAL }),
    update: { ChangedRadio: ($, { value }) => $.evolve({ radioMaterial: value }) },
    view: (h, model) => MaterialChoice(h, { key: 'radio-material', props: { label: 'Secondary finish', description: 'Backup specification', required: true, control: 'radios', options: MATERIAL_OPTIONS, value: model.radioMaterial }, onEmit: { Changed: ({ value }) => RadioMessage.ChangedRadio({ value }) } }),
});

const SelectSurface = Html.component({ name: 'SelectSurface', model: Schema.Struct({ selectMaterial: Schema.NullOr(MaterialValue) }), message: SelectMessage }).make({
    init: () => ({ selectMaterial: null }),
    update: { ChangedSelect: ($, { value }) => $.evolve({ selectMaterial: value }) },
    view: (h, model) =>
        MaterialChoice(h, {
            key: 'select-material',
            props: { label: 'Material', description: 'Choose surface finish', required: true, control: 'select', options: MATERIAL_OPTIONS, value: model.selectMaterial, errors: model.selectMaterial === null ? ['Selection required'] : [] },
            onEmit: { Changed: ({ value }) => SelectMessage.ChangedSelect({ value }) },
        }),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'exercises Choice radios and select, passes axe-core, and renders valid HTML',
    Effect.fnUntraced(function* () {
        const radioContainer = yield* createMainContainer;
        yield* BrowserHost.mountEffect(RadioSurface, {}, radioContainer, { head: false });
        const radioLimestone = page.getByRole('radio', { name: /Limestone/v });
        const radioSteel = page.getByRole('radio', { name: 'Steel' });
        assert.strictEqual(radioLimestone.element().getAttribute('aria-checked'), 'true');
        assert.isTrue(page.getByRole('radio', { name: 'Marble' }).element().hasAttribute('disabled'));
        yield* Effect.promise(() => userEvent.click(radioSteel));
        yield* Effect.promise(() => expect.poll(() => radioSteel.element().getAttribute('aria-checked')).toBe('true'));
        yield* Accessibility.assert(radioContainer);

        const selectContainer = yield* createMainContainer;
        yield* BrowserHost.mountEffect(SelectSurface, {}, selectContainer, { head: false });
        const combobox = page.getByRole('combobox', { name: 'Material' });
        assert.strictEqual(combobox.element().getAttribute('aria-required'), 'true');
        assert.strictEqual(combobox.element().getAttribute('aria-invalid'), 'true');
        yield* Accessibility.assert(selectContainer);

        yield* Effect.promise(() => userEvent.click(combobox));
        yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-expanded')).toBe('true'));

        const description = yield* queryHtml(selectContainer, '[role="listbox"] [data-choice-description]');
        const limestone = page.getByRole('option', { name: /Limestone/v });
        assert.strictEqual(description.textContent, 'Honed matte finish');
        assert.strictEqual(limestone.element().getAttribute('aria-describedby'), description.id);
        assert.strictEqual(page.getByRole('option', { name: 'Marble' }).element().getAttribute('aria-disabled'), 'true');
        yield* Accessibility.assert(selectContainer);

        yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Steel' })));
        yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-expanded')).toBe('false'));
        yield* Effect.promise(() => expect.poll(() => combobox.element().getAttribute('aria-invalid')).toBeNull());
        yield* Accessibility.assert(selectContainer);

        const renderedRadio = yield* HtmlServer.renderToHtml(RadioSurface, {});
        const renderedSelect = yield* HtmlServer.renderToHtml(SelectSurface, {});
        yield* validateHtml(HtmlServer.document(DOCUMENT_SHELL, renderedRadio));
        yield* validateHtml(HtmlServer.document(DOCUMENT_SHELL, renderedSelect));
    }, Effect.scoped),
);

it.effect(
    'hydrates RadioSurface and SelectSurface via Ssr.ssr',
    Effect.fnUntraced(
        function* () {
            const radioSsr = yield* Ssr.ssr(RadioSurface, {});
            const selectSsr = yield* Ssr.ssr(SelectSurface, {});
            assert.include(radioSsr.adopted, '/RadioSurface');
            assert.include(selectSsr.adopted, '/SelectSurface');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
