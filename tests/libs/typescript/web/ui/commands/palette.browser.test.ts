import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PaletteCases } from '#/commands/palette.cases';

// --- [VALUES] --------------------------------------------------------------------------

const UNDECIDABLE_REASONS = new Set(['Element content contains only non-text characters', 'Element content is too short to determine if it is actual text content', 'Element has no value; test color contrast with a value entered']);

const REGISTERED_HOTKEYS = 8;

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('combobox', { name: 'Search' });

const palette = page.getByRole('dialog', { name: 'Commands' });

const getOption = (name: string) => page.getByRole('option', { name, exact: true });

const getLabel = (row: Element | null) => row?.querySelector('[part~="text"] > span')?.textContent;

const getHighlightedLabel = () => {
    const id = field.element().getAttribute('aria-activedescendant');
    return id === null ? undefined : getLabel(document.getElementById(id));
};

const getLabels = () => page.getByRole('option').elements().map(getLabel);

const expectHighlighted = (name: string) => Effect.promise(() => expect.poll(getHighlightedLabel).toBe(name));

const expectClosed = () => Effect.promise(() => expect.element(palette).not.toBeInTheDocument());

const scanPalette = () => Effect.promise(() => scanAccessibility(palette.element())).pipe(Effect.map((found) => found.filter(({ outcome, reasons }) => outcome === 'violations' || !reasons.every((reason) => UNDECIDABLE_REASONS.has(reason)))));

const forgetRecentCommands = Effect.sync(() => {
    document.cookie = 'RecentCommands=; path=/; max-age=0';
});

const reopenDrawing = Effect.fnUntraced(function* (state: (typeof PaletteCases)[keyof typeof PaletteCases]) {
    const drawing = yield* openCase(state);
    yield* Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() >= REGISTERED_HOTKEYS));
    return { ...drawing, openPalette: Effect.andThen(drawing.chord('k'), drawing.focused(field)) };
});

const openDrawing = (state: Parameters<typeof reopenDrawing>[0]) => Effect.andThen(forgetRecentCommands, reopenDrawing(state));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'finds a command by its initials, runs it once closed, and gives focus back',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        const title = page.getByRole('textbox', { name: 'Sheet title' });
        yield* Effect.promise(() => userEvent.click(title));
        yield* openPalette;
        yield* keys('sd');
        yield* expectHighlighted('Save drawing');
        yield* keys('{Enter}{Enter}');
        yield* expectClosed();
        yield* reads('Log', 'save');
        yield* focused(title);
        yield* openPalette;
        assert.strictEqual(getLabels()[0], 'Save drawing');
    }),
);

it.live(
    'puts what was run last on top, also after the page is loaded again',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(
            Effect.gen(function* () {
                const { keys, openPalette, reads } = yield* openDrawing(PaletteCases.page);
                yield* openPalette;
                yield* keys('1:100{Enter}');
                yield* reads('Log', '1:100');
            }),
        );
        const { openPalette } = yield* reopenDrawing(PaletteCases.page);
        yield* openPalette;
        yield* expectHighlighted('1:100');
        yield* forgetRecentCommands;
    }),
);

it.live(
    'puts the group of the best match first, and returns to the declared order once the text is gone',
    Effect.fnUntraced(function* () {
        const { keys, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        const rest = getLabels();
        yield* keys('scale');
        yield* expectHighlighted('Change scale…');
        yield* keys('{Escape}');
        yield* Effect.promise(() => expect.poll(getLabels).toEqual(rest));
    }),
);

it.live(
    'opens a page of commands, keeps it under a held Backspace, and goes back to the row it left',
    Effect.fnUntraced(function* () {
        const { keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keys('change{Enter}');
        yield* expectHighlighted('1:50');
        yield* keys('x{Backspace>4/}');
        yield* expectHighlighted('1:50');
        yield* keys('{Backspace}');
        yield* expectHighlighted('Change scale…');
        yield* Effect.promise(() => expect.element(field).toHaveValue('change'));
        yield* keys('{Enter}{ArrowDown}{Enter}');
        yield* expectClosed();
        yield* reads('Log', '1:100');
    }),
);

it.live(
    'shows what one can do with the highlighted room, and runs it by its key from the field',
    Effect.fnUntraced(function* () {
        const { chord, focused, keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keys('courtyard');
        yield* expectHighlighted('Courtyard');
        yield* chord('k');
        yield* expectHighlighted('Open room');
        yield* focused(field);
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* chord('k');
        yield* expectHighlighted('Courtyard');
        yield* chord('e');
        yield* expectClosed();
        yield* reads('Log', 'rename courtyard');
        yield* openPalette;
        yield* keys('{Enter}');
        yield* reads('Log', 'rename courtyard, open courtyard');
    }),
);

it.live(
    'leaves a chord that edits text to the field, and runs it on an empty one',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keys('find{Enter}');
        yield* expectHighlighted('Entrance hall');
        yield* keys('arch');
        yield* expectHighlighted('Archive');
        yield* chord('{Backspace}');
        yield* Effect.promise(() => expect.element(palette).toBeVisible());
        yield* Effect.promise(() => userEvent.clear(field));
        yield* expectHighlighted('Entrance hall');
        yield* chord('{Backspace}');
        yield* reads('Log', 'remove entrance-hall');
    }),
);

it.live(
    'says why a command waits, and refuses it by row and by key',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads, openPalette } = yield* openDrawing(PaletteCases.busy);
        yield* chord('{Shift>}p{/Shift}');
        yield* openPalette;
        yield* keys('publish');
        yield* expectHighlighted('Publish set');
        yield* Effect.promise(() => expect.element(getOption('Publish set')).toHaveAccessibleDescription('Wait for the upload'));
        yield* keys('{Enter}');
        yield* Effect.promise(() => expect.element(palette).toBeVisible());
        yield* reads('Log', '');
    }),
);

it.live(
    'hands an unmatched text to the commands that can use it',
    Effect.fnUntraced(function* () {
        const { keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keys('9 saunas');
        yield* expectHighlighted('Add room by area');
        assert.deepStrictEqual(getLabels(), ['Add room by area']);
        yield* Effect.promise(() => userEvent.fill(field, 'Sauna'));
        yield* Effect.promise(() => expect.element(palette.getByText('No results for “Sauna”').first()).toBeVisible());
        yield* expectHighlighted('Create room');
        yield* keys('{Enter}');
        yield* reads('Log', 'create Sauna');
    }),
);

it.live(
    'asks for each value a command needs, says why one is refused, and opens there by the key of the command',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads } = yield* openDrawing(PaletteCases.page);
        yield* chord('{Shift>}a{/Shift}');
        yield* Effect.promise(() => expect.element(page.getByRole('textbox', { name: 'Name' })).toHaveFocus());
        yield* keys('Sauna{Enter}');
        const area = page.getByRole('textbox', { name: 'Area' });
        yield* Effect.promise(() => expect.element(area).toHaveFocus());
        yield* keys('0{Enter}');
        yield* Effect.promise(() => expect.element(area).toHaveAccessibleDescription('Enter an area above zero'));
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* keys('{Backspace}12{Enter}');
        yield* expectClosed();
        yield* reads('Log', 'add Sauna of 12');
    }),
);

it.live(
    'stays open for a switch and shows its new state',
    Effect.fnUntraced(function* () {
        const { keys, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* Effect.promise(() => expect.element(getOption('Show grid')).toHaveAttribute('aria-checked', 'true'));
        yield* keys('grid{Enter}');
        yield* Effect.promise(() => expect.element(getOption('Show grid')).toHaveAttribute('aria-checked', 'false'));
    }),
);

it.live(
    'gives one key to the pane in use, by focus and by press, and puts what that pane offers on top',
    Effect.fnUntraced(function* () {
        const { chord, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Left pane' })));
        yield* chord('d');
        yield* reads('Log', 'split Left');
        yield* Effect.promise(() => userEvent.click(page.getByRole('region', { name: 'Right' }), { position: { x: 300, y: 4 } }));
        yield* chord('d');
        yield* reads('Log', 'split Left, split Right');
        yield* openPalette;
        yield* expectHighlighted('Split pane');
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Right' }).getByRole('option', { name: 'Split pane' })).toBeVisible());
    }),
);

it.live(
    'repeats a held key where the command goes on, follows a link, and runs nothing again when its view comes back',
    Effect.fnUntraced(function* () {
        const { keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* keys('{ArrowRight>3/}');
        yield* reads('Log', 'nudge, nudge, nudge');
        yield* openPalette;
        yield* keys('handbook{Enter}');
        yield* Effect.promise(() => expect.poll(() => location.hash).toBe('#handbook'));
        yield* Effect.promise(() => userEvent.dblClick(page.getByRole('button', { name: 'Leave' })));
        yield* openPalette;
        yield* reads('Log', 'nudge, nudge, nudge');
    }),
);

it.live(
    'opens again while it is still leaving',
    Effect.fnUntraced(function* () {
        const { chord, focused, keys } = yield* openDrawing(PaletteCases.page);
        yield* chord('k');
        yield* focused(field);
        yield* keys('save{Escape}{Escape}');
        yield* chord('k');
        yield* focused(field);
        yield* Effect.promise(() => expect.element(field).toHaveValue(''));
        yield* expectHighlighted('Save drawing');
    }),
);

it.live(
    'opens from a button of the page, and gives focus back to it',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openDrawing(PaletteCases.page);
        const button = page.getByRole('button', { name: 'Commands' });
        yield* Effect.promise(() => userEvent.click(button));
        yield* focused(field);
        yield* expectHighlighted('Save drawing');
        yield* keys('{Escape}');
        yield* expectClosed();
        yield* focused(button);
    }),
);

it.live(
    'stands in the page, follows what the page offers, and takes focus by its key',
    Effect.fnUntraced(function* () {
        const { chord, focused, keys, reads } = yield* openDrawing(PaletteCases.inline);
        yield* Effect.promise(() => expect.element(getOption('Save drawing')).toBeVisible());
        yield* chord('k');
        yield* focused(field);
        yield* keys('scale{Enter}{ArrowDown}{Enter}');
        yield* reads('Log', '1:100');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Leave' })));
        yield* Effect.promise(() => expect.element(getOption('Save drawing')).not.toBeInTheDocument());
    }),
);

it.live(
    'offers what the open dialog offers, and the page again once it closes',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Settings' })));
        yield* chord('s');
        yield* reads('Log', 'reset');
        yield* openPalette;
        assert.deepStrictEqual(getLabels(), ['Reset settings']);
        yield* keys('{Escape}');
        yield* expectClosed();
        yield* keys('{Escape}');
        yield* Effect.promise(() => expect.element(page.getByRole('dialog', { name: 'Settings' })).not.toBeInTheDocument());
        yield* chord('s');
        yield* reads('Log', 'reset, save');
    }),
);

it.live(
    'asks whoever holds the rows for what is typed, and says so while they load',
    Effect.fnUntraced(function* () {
        const { keys, reads, openPalette } = yield* openDrawing(PaletteCases.loading);
        yield* openPalette;
        yield* keys('standards{Enter}');
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).toHaveTextContent('Search standards…, Loading'));
        yield* keys('919');
        yield* expectHighlighted('DIN 919 joinery');
        yield* keys('{Enter}');
        yield* reads('Log', 'standard din');
    }),
);

it.live(
    'says that the results could not be loaded, in place of finding none',
    Effect.fnUntraced(function* () {
        const { keys, openPalette } = yield* openDrawing(PaletteCases.failed);
        yield* openPalette;
        yield* keys('standards{Enter}');
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).toHaveTextContent('Search standards…, Could not load results'));
        yield* keys('mortar');
        yield* Effect.promise(() => expect.element(palette.getByText('Could not load results', { exact: true })).toBeVisible());
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).not.toHaveTextContent('No results'));
    }),
);

it.live(
    'steps past the ends on a fresh press, stops there under a held key, and jumps by group',
    Effect.fnUntraced(function* () {
        const { keys, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keys('{ArrowUp}');
        yield* Effect.promise(() => expect.poll(getHighlightedLabel).toBe(getLabels().at(-1)));
        yield* keys('{ArrowDown}');
        yield* expectHighlighted('Save drawing');
        yield* keys('{ArrowDown>20/}');
        yield* Effect.promise(() => expect.poll(getHighlightedLabel).toBe(getLabels().at(-1)));
        yield* keys('{Home}{Alt>}{ArrowDown}{/Alt}');
        yield* expectHighlighted('Show grid');
        yield* keys('{Alt>}{ArrowDown}{/Alt}');
        yield* expectHighlighted('Find room…');
        yield* keys('{Alt>}{ArrowUp}{/Alt}');
        yield* expectHighlighted('Show grid');
    }),
);

it.live(
    'follows the pointer, runs on a press, and never gives up the field',
    Effect.fnUntraced(function* () {
        const { focused, reads, openPalette } = yield* openDrawing(PaletteCases.preview);
        yield* openPalette;
        yield* Effect.promise(() => userEvent.hover(getOption('Save drawing')));
        yield* Effect.promise(() => userEvent.hover(getOption('Publish set')));
        yield* expectHighlighted('Publish set');
        yield* Effect.promise(() => expect.element(page.getByRole('complementary', { name: 'Publish set' })).toHaveTextContent('About Publish set'));
        yield* focused(field);
        yield* Effect.promise(() => userEvent.click(getOption('Publish set')));
        yield* reads('Log', 'publish');
    }),
);

it.live(
    'holds ten thousand rooms, draws a hundred, and passes an accessibility scan',
    Effect.fnUntraced(function* () {
        const { keys, reads, openPalette } = yield* openDrawing(PaletteCases.many);
        yield* openPalette;
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* keys('find{Enter}');
        yield* expectHighlighted('Room 0');
        assert.strictEqual(getLabels().length, 100);
        yield* keys('room 9876');
        yield* expectHighlighted('Room 9876');
        yield* keys('{Enter}');
        yield* reads('Log', 'open 9876');
    }),
);
