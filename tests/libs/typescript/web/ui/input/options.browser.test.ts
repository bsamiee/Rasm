import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Array, Effect } from 'effect';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { type Locator, page, userEvent } from 'vitest/browser';
import { OptionsCases } from '#/input/options.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const material = page.getByRole('combobox', { name: 'Material' });

const tags = page.getByRole('combobox', { name: 'Tags' });

const option = (name: string) => page.getByRole('option', { name });

const press = (locator: Locator) => Effect.promise(() => userEvent.click(locator));

const lists = (...names: readonly string[]) => Effect.promise(() => expect.poll(() => Array.map(page.getByRole('option').elements(), ({ textContent }) => textContent)).toStrictEqual(names));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(['choice', 'segments', 'cards'] as const)('chooses by a press, an arrow and a letter, past a row that says why it is refused (%s)', (state) =>
    Effect.gen(function* () {
        const { keyboard, expectStatus } = yield* openCase(OptionsCases[state]);
        const marble = page.getByRole('radio', { name: 'Marble' });
        yield* Effect.promise(() => expect.element(marble).toBeDisabled());
        assert.strictEqual(marble.element().getAttribute('aria-description'), 'Sold out');
        yield* press(page.getByRole('radio', { name: 'Limestone' }));
        yield* expectStatus('Value', 'matt');
        yield* keyboard('{ArrowRight}');
        yield* expectStatus('Value', 'brushed');
        yield* keyboard('a');
        yield* expectStatus('Value', 'matt');
    }),
);

it.live.each(['choice', 'segments', 'cards'] as const)('marks the choice in forced colors, where the page keeps none of its own (%s)', (state) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(OptionsCases[state]);
        yield* emulateMedia({ forcedColors: 'active' });
        yield* press(page.getByRole('radio', { name: 'Limestone' }));
        yield* expectStatus('Value', 'matt');
        const paint = (name: string) => getComputedStyle(page.getByRole('radio', { name }).element()).backgroundColor;
        yield* Effect.promise(() => expect.poll(() => paint('Limestone') === paint('Steel')).toBe(false));
    }),
);

it.live(
    'opens a select, names what each row adds, and clears its error with the choice',
    Effect.fnUntraced(function* () {
        const { container, expectStatus } = yield* openCase(OptionsCases.select);
        yield* Effect.promise(() => expect.element(material).toBeInvalid());
        const arrow = container.querySelector('.part-Select-icon');
        assert.isNotNull(arrow);
        assert.strictEqual(getComputedStyle(arrow).backgroundColor, 'rgba(0, 0, 0, 0)');
        yield* press(material);
        yield* Effect.promise(() => expect.element(option('Limestone')).toHaveAttribute('aria-description', 'Honed matte finish'));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* press(option('Steel'));
        yield* expectStatus('Value', 'brushed');
        yield* Effect.promise(() => expect.element(material).toHaveAttribute('aria-expanded', 'false'));
        yield* Effect.promise(() => expect.element(material).toBeValid());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.live.each(['clearedSelect', 'clearedCombobox', 'clearedChoice'] as const)('takes an answer back by its button, and gives the focus to the field (%s)', (state) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(OptionsCases[state]);
        const role = state === 'clearedChoice' ? 'radio' : 'option';
        yield* role === 'option' ? press(material) : Effect.void;
        yield* press(page.getByRole(role, { name: 'Steel' }));
        yield* expectStatus('Value', 'brushed');
        yield* press(page.getByRole('button', { name: 'Clear Material' }));
        yield* expectStatus('Value', 'none');
        yield* Effect.promise(() => expect.poll(() => document.activeElement?.matches('.part-Field-member, .part-Field-control')).toBe(true));
    }),
);

it.live.each(['busySelect', 'busyCombobox', 'busyChoice'] as const)('keeps its answer while it is being saved (%s)', (state) =>
    Effect.gen(function* () {
        const { keyboard, expectStatus } = yield* openCase(OptionsCases[state]);
        yield* state === 'busyChoice' ? press(page.getByRole('radio', { name: 'Steel' })) : press(material);
        yield* keyboard('{ArrowDown}{Enter}');
        yield* expectStatus('Value', 'none');
    }),
);

it.live.each([
    { state: 'loadingChoice', text: 'Loading' },
    { state: 'loadingSelect', text: 'Loading' },
    { state: 'loadingCombobox', text: 'Loading' },
    { state: 'failedChoice', text: 'The options could not be loaded' },
    { state: 'failedSelect', text: 'The options could not be loaded' },
    { state: 'failedCombobox', text: 'The options could not be loaded' },
] as const)('says why it has nothing to offer yet ($state)', ({ state, text }) =>
    Effect.gen(function* () {
        yield* openCase(OptionsCases[state]);
        yield* state === 'loadingChoice' || state === 'failedChoice' ? Effect.void : press(material);
        yield* Effect.promise(() => expect.element(page.getByText(text)).toBeVisible());
    }),
);

it.live.each([
    { state: 'reloadingChoice', text: 'Loading', names: ['Limestone', 'Marble', 'Steel'] },
    { state: 'reloadingSelect', text: 'Loading', names: ['Limestone', 'Marble', 'Steel'] },
    { state: 'reloadingCombobox', text: 'Loading', names: ['Limestone', 'Marble', 'Steel'] },
    { state: 'missingChoice', text: 'The options could not be loaded', names: ['Steel'] },
    { state: 'missingSelect', text: 'The options could not be loaded', names: ['Steel'] },
    { state: 'missingCombobox', text: 'The options could not be loaded', names: ['Steel'] },
] as const)('keeps the options it had and the answer by its label, beside what became of the load ($state)', ({ state, text, names }) =>
    Effect.gen(function* () {
        yield* openCase(OptionsCases[state]);
        const role = state === 'reloadingChoice' || state === 'missingChoice' ? 'radio' : 'option';
        yield* state === 'reloadingSelect' || state === 'missingSelect' ? Effect.promise(() => expect.element(material).toHaveTextContent('Steel')) : Effect.void;
        yield* state === 'reloadingCombobox' || state === 'missingCombobox' ? Effect.promise(() => expect.element(material).toHaveValue('Steel')) : Effect.void;
        yield* role === 'radio' ? Effect.void : press(material);
        yield* Effect.promise(() => expect.element(page.getByText(text)).toBeVisible());
        yield* Effect.forEach(names, (name) => Effect.promise(() => expect.element(page.getByRole(role, { name })).toBeVisible()), { discard: true });

        expect(page.getByRole(role).elements()).toHaveLength(names.length);
    }),
);

it.live(
    'offers what a remote search answers and nothing beside it, whatever its labels say',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(OptionsCases.remoteCombobox);
        yield* press(material);
        yield* keyboard('bru');
        yield* lists('Steel');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', 'brushed');
        yield* Effect.promise(() => expect.element(material).toHaveValue('Steel'));
        yield* Effect.promise(() => userEvent.fill(material, 'cedar'));
        yield* Effect.promise(() => expect.element(page.getByText('No results')).toBeVisible());
        yield* lists();
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(material).toHaveValue('Steel'));
    }),
);

it.live(
    'takes an answer of a select back by Backspace',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(OptionsCases.clearedSelect);
        yield* press(material);
        yield* press(option('Steel'));
        yield* expectFocus(material);
        yield* keyboard('{Backspace}');
        yield* expectStatus('Value', 'none');
    }),
);

it.live(
    'finds a row as it is typed, without its accent, and shows the chosen label again after another search',
    Effect.fnUntraced(function* () {
        const { container, keyboard, expectStatus } = yield* openCase(OptionsCases.combobox);
        yield* press(material);
        yield* keyboard('{ArrowDown}');
        yield* expectStatus('Highlighted', 'matt');
        yield* keyboard('lime');
        yield* Effect.promise(() => expect.poll(() => page.getByRole('option').elements().length).toBe(1));

        const findings = yield* Effect.promise(() => scanAccessibility(container));

        expect(findings.filter(({ outcome }) => outcome === 'violations')).toStrictEqual([]);

        yield* keyboard('{Enter}');
        yield* expectStatus('Value', 'matt');
        yield* Effect.promise(() => expect.element(material).toHaveValue('Limestone'));
        yield* Effect.promise(() => userEvent.fill(material, 'ste'));
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(material).toHaveValue('Limestone'));
        yield* expectStatus('Value', 'matt');
    }),
);

it.live(
    'gathers tags by search, makes one the list lacks, stops at the limit and takes one off',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(OptionsCases.tagSearch);
        yield* press(tags);
        yield* keyboard('eco');
        yield* lists('École', 'Create “eco”');
        yield* keyboard('{Enter}');
        yield* expectStatus('Value', 'École');
        yield* press(tags);
        yield* keyboard('brick');
        yield* lists('Create “brick”');
        yield* press(option('Create “brick”'));
        yield* expectStatus('Value', 'École brick');
        yield* press(page.getByRole('button', { name: 'Remove École' }));
        yield* expectStatus('Value', 'brick');
    }),
);

it.live.each(['tagBoxes', 'tagSelect'] as const)('keeps the order of picks and refuses the fourth of three (%s)', (state) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(OptionsCases[state]);
        const role = state === 'tagBoxes' ? 'checkbox' : 'option';
        yield* role === 'option' ? press(tags) : Effect.void;
        yield* Effect.forEach(['Oak', 'Glass', 'Concrete'], (name) => press(page.getByRole(role, { name })), { discard: true });
        yield* expectStatus('Value', 'Oak Glass Concrete');
        yield* Effect.promise(() => expect.element(page.getByRole(role, { name: 'École' })).toHaveAttribute('aria-description', 'At most 3'));
        yield* press(page.getByRole(role, { name: 'Glass' }));
        yield* expectStatus('Value', 'Oak Concrete');
    }),
);

it.live(
    'takes a reason in own words beside the ones offered',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(OptionsCases.reason);
        yield* press(page.getByRole('radio', { name: 'Too late' }));
        yield* expectStatus('Value', 'late');
        yield* press(page.getByRole('radio', { name: 'Another reason' }));
        yield* Effect.promise(() => userEvent.fill(page.getByRole('textbox', { name: 'Another reason' }), 'Moved away'));
        yield* expectStatus('Value', 'Moved away');
        yield* Effect.promise(() => expect.element(page.getByRole('radio', { name: 'Another reason' })).toBeChecked());
    }),
);

it.live(
    'keeps a place the list does not have',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(OptionsCases.place);
        yield* press(page.getByRole('combobox', { name: 'Place' }));
        yield* keyboard('Ravenna');
        yield* expectStatus('Value', 'Ravenna');
        yield* keyboard('{Tab}');
        yield* expectStatus('Value', 'Ravenna');
    }),
);

it.effect.each(['choice', 'select', 'combobox'] as const)(
    'server-renders %s as valid HTML that hydrates without being replaced',
    Effect.fnUntraced(function* (control) {
        const { html, adopted } = yield* Ssr.ssr(OptionsCases.choice.component, { control });
        yield* validateHtml(`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Material</title></head><body>${html}</body></html>`);
        assert.include(adopted, '/MaterialForm');
    }, Effect.provide(TestHost.layer())),
);
