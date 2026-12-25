import { assert, expect, it } from '@effect/vitest';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { type Locator, page, userEvent } from 'vitest/browser';
import { ChoicesCases } from '#/kit/choices.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const fruit = page.getByRole('combobox', { name: 'Fruit' });

const search = page.getByRole('combobox', { name: 'Search' });

const popup = page.getByRole('dialog');

const option = (name: string) => page.getByRole('option', { name, exact: true });

const press = (locator: Locator) => Effect.promise(() => userEvent.click(locator));

const focus = (locator: Locator) => Effect.sync(() => locator.element().focus());

const shows = (name: string) => Effect.promise(() => expect.element(option(name)).toBeVisible());

const highlights = (name: string) => Effect.promise(() => expect.element(option(name)).toHaveAttribute('data-highlighted'));

const holds = (text: string) => Effect.promise(() => expect.element(search).toHaveValue(text));

const lists = (...names: readonly string[]) =>
    Effect.promise(() =>
        expect
            .poll(() =>
                page
                    .getByRole('option')
                    .elements()
                    .map(({ textContent }) => textContent),
            )
            .toStrictEqual(names),
    );

const readerPress = (locator: Locator) =>
    Effect.sync(() => {
        const init = { bubbles: true, cancelable: true, composed: true, button: 0, detail: 0 };
        const contact = { ...init, isPrimary: true, pointerType: 'mouse', width: 1, height: 1, pressure: 0 };
        [new PointerEvent('pointerdown', contact), new MouseEvent('mousedown', init), new PointerEvent('pointerup', contact), new MouseEvent('mouseup', init), new PointerEvent('click', contact)].forEach((event) => {
            locator.element().dispatchEvent(event);
        });
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'walks a long select by the arrow keys while the mouse rests on it',
    Effect.fnUntraced(function* () {
        const { keys, point, within } = yield* openCase(ChoicesCases.rows);
        yield* press(fruit);
        yield* shows('Row 3');
        const at = within(option('Row 3'));
        yield* point(at(20, 10), at(22, 12));
        yield* highlights('Row 3');
        yield* Effect.forEach(
            Array.makeBy(9, (step) => `Row ${step + 4}`),
            (row) => Effect.andThen(keys('{ArrowDown}'), highlights(row)),
            { discard: true },
        );
    }),
);

it.live.each([
    { state: 'select', opens: option('Apple'), first: [] },
    { state: 'search', opens: search, first: ['{ArrowDown}'] },
] as const)('opens for a press of a screen reader, and stays open for the choice ($state)', ({ state, opens, first }) =>
    Effect.gen(function* () {
        const { focused, keys, reads } = yield* openCase(ChoicesCases[state]);
        yield* readerPress(fruit);
        yield* focused(opens);
        yield* Effect.forEach(first, keys);
        yield* highlights('Apple');
        yield* keys('{Enter}');
        yield* reads('Log', 'open pick Apple close');
    }),
);

it.live.each(['select', 'search'] as const)('stays open for a quick press that ends beside its button (%s)', (state) =>
    Effect.gen(function* () {
        const { point, reads, within } = yield* openCase(ChoicesCases[state]);
        const at = within(fruit);
        yield* point({ ...at(4, 12), keys: '[MouseLeft>]' });
        yield* reads('Log', 'open');
        yield* point(at(-3, 12), { keys: '[/MouseLeft]' });
        yield* press(option('Banana'));
        yield* reads('Log', 'open pick Banana close');
    }),
);

it.live(
    'opens a select once for an Enter held down, and picks nothing with it',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ChoicesCases.select);
        yield* focus(fruit);
        yield* keys('{Enter>6/}');
        yield* highlights('Apple');
        yield* keys('{ArrowDown}');
        yield* highlights('Apricot');
        yield* keys('{Enter}');
        yield* reads('Log', 'open pick Apricot close');
    }),
);

it.live(
    'picks once for an Enter held down, and sends the form with the next one alone',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ChoicesCases.field);
        yield* press(fruit);
        yield* keys('ban');
        yield* lists('Banana');
        yield* keys('{ArrowDown}');
        yield* highlights('Banana');
        yield* keys('{Enter>6/}');
        yield* reads('Log', 'open pick Banana close');
        yield* keys('{Enter}');
        yield* reads('Log', 'open pick Banana close send');
    }),
);

it.live.each(['select', 'field'] as const)('opens and closes by Alt with an arrow, as a native select does (%s)', (state) =>
    Effect.gen(function* () {
        const { keys, reads } = yield* openCase(ChoicesCases[state]);
        yield* focus(fruit);
        yield* keys('{Alt>}{ArrowDown}{/Alt}');
        yield* reads('Log', 'open');
        yield* keys('{Alt>}{ArrowUp}{/Alt}');
        yield* reads('Log', 'open close');
    }),
);

it.live(
    'shows where the keys go after a press on the label',
    Effect.fnUntraced(function* () {
        const { focused, reads } = yield* openCase(ChoicesCases.select);
        yield* press(fruit);
        yield* press(option('Banana'));
        yield* reads('Log', 'open pick Banana close');
        yield* press(page.getByText('Fruit', { exact: true }));
        yield* focused(fruit);
        yield* Effect.promise(() => expect.poll(() => fruit.element().matches(':focus-visible')).toBe(true));
    }),
);

it.live(
    'keeps the form unsent and the search open for an Enter that finds nothing',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads } = yield* openCase(ChoicesCases.search);
        yield* press(fruit);
        yield* focused(search);
        yield* keys('zzz');
        yield* lists();
        yield* keys('{Enter}');
        yield* Effect.promise(() => userEvent.fill(search, 'ban'));
        yield* lists('Banana');
        yield* keys('{ArrowDown}');
        yield* highlights('Banana');
        yield* keys('{Enter}');
        yield* reads('Log', 'open pick Banana close');
    }),
);

it.live(
    'types on after a press beside the list of a search',
    Effect.fnUntraced(function* () {
        const { focused, keys, point, within } = yield* openCase(ChoicesCases.search);
        yield* press(fruit);
        yield* focused(search);
        yield* shows('Apple');
        yield* point({ ...within(popup)(4, 4), keys: '[MouseLeft]' });
        yield* keys('gr');
        yield* holds('gr');
        yield* lists('Grape');
    }),
);

it.live(
    'takes a tag off again with a second Enter, and adds no other',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads } = yield* openCase(ChoicesCases.tags);
        yield* press(fruit);
        yield* focused(search);
        yield* keys('zu');
        yield* highlights('Zucchini');
        yield* keys('{Enter}');
        yield* holds('');
        yield* highlights('Zucchini');
        yield* Effect.promise(() => expect.poll(() => option('Zucchini').element().getBoundingClientRect().bottom - page.getByRole('listbox').element().getBoundingClientRect().bottom).toBeLessThanOrEqual(1));
        yield* keys('{Enter}');
        yield* reads('Log', 'open pick Zucchini pick ');
    }),
);

it.live(
    'goes back to the chosen row once a search is erased',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(ChoicesCases.chosen);
        yield* press(fruit);
        yield* focused(search);
        yield* keys('b');
        yield* lists('Banana', 'Blueberry');
        yield* keys('{Backspace}');
        yield* highlights('Orange');
        yield* keys('{ArrowDown}');
        yield* highlights('Peach');
    }),
);

it.live(
    'keeps a search above its button while typing shortens the list',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(ChoicesCases.search, { style: 'padding-block-start: 520px' });
        yield* press(fruit);
        yield* focused(search);
        yield* shows('Apple');
        const above = Effect.andThen(
            Effect.all([nextFrame, nextFrame]),
            Effect.sync(() => assert.isAtMost(popup.element().getBoundingClientRect().bottom, fruit.element().getBoundingClientRect().top + 1)),
        );
        yield* above;
        yield* keys('zu');
        yield* lists('Zucchini');
        yield* above;
    }),
);

it.effect(
    'finds a city by its letters without their accents',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ChoicesCases.cities);
        yield* focus(fruit);
        yield* keys('eco');
        yield* reads('Log', 'pick École');
    }),
);

it.live(
    'previews the row a person is on, and ends the preview with the popup',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ChoicesCases.select);
        yield* focus(fruit);
        yield* keys('{ArrowDown}');
        yield* reads('Preview', 'Apple');
        yield* keys('{ArrowDown}');
        yield* reads('Preview', 'Apricot');
        yield* keys('{Escape}');
        yield* reads('Preview', 'none');
    }),
);

it.live(
    'draws a line between options that a screen reader passes over',
    Effect.fnUntraced(function* () {
        yield* openCase(ChoicesCases.select);
        yield* press(fruit);
        yield* shows('Apple');
        const findings = yield* Effect.promise(() => scanAccessibility(page.getByRole('listbox').element()));
        assert.deepStrictEqual(
            Array.filter(findings, ({ rule }) => rule === 'aria-required-children'),
            [],
        );
    }),
);
