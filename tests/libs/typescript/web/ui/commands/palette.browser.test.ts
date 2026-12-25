import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PaletteCases } from '#/commands/palette.cases';

// --- [VALUES] --------------------------------------------------------------------------

const UNDECIDABLE_REASONS = new Set(['Element content contains only non-text characters', 'Element content is too short to determine if it is actual text content', 'Element has no value; test color contrast with a value entered']);

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('combobox', { name: 'Search' });

const palette = page.getByRole('dialog', { name: 'Commands' });

const getOption = (name: string) => page.getByRole('option', { name, exact: true });

const getLabel = (row: Element | null) => row?.querySelector('.part-text > span')?.textContent;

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
    return { ...drawing, openPalette: Effect.andThen(drawing.pressShortcut('k'), drawing.expectFocus(field)) };
});

const openDrawing = (state: Parameters<typeof reopenDrawing>[0]) => Effect.andThen(forgetRecentCommands, reopenDrawing(state));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'finds a command by its initials, runs it once closed, and gives focus back',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        const title = page.getByRole('textbox', { name: 'Sheet title' });
        yield* Effect.promise(() => userEvent.click(title));
        yield* openPalette;
        yield* keyboard('sd');
        yield* expectHighlighted('Save drawing');
        yield* keyboard('{Enter}{Enter}');
        yield* expectClosed();
        yield* expectStatus('Log', 'save');
        yield* expectFocus(title);
        yield* openPalette;
        assert.strictEqual(getLabels()[0], 'Save drawing');
    }),
);

it.live(
    'runs an action from the palette as its button and its menu do',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, openPalette, expectStatus } = yield* openDrawing(PaletteCases.files);
        yield* openPalette;
        yield* keyboard('Export');
        yield* expectHighlighted('Export drawing');
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.poll(() => page.getByRole('button', { name: 'Export drawing' }).element().textContent).toBe('Export drawing Exported as a PDF'));
        yield* openPalette;
        yield* keyboard('Clear drawing{Enter}');
        yield* expectStatus('Log', 'ask before clearing');
        yield* openPalette;
        yield* keyboard('Share drawing{Enter}');
        yield* expectStatus('Log', 'ask before clearing, share');
        yield* openPalette;
        yield* keyboard('Share drawing');
        yield* pressShortcut('k');
        yield* expectHighlighted('Copy a link');
        yield* keyboard('{ArrowDown}{Enter}');
        yield* expectHighlighted('Joiner');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'ask before clearing, share, send to the joiner');
    }),
);

it.live(
    'puts what was run last on top, also after the page is loaded again',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(
            Effect.gen(function* () {
                const { keyboard, openPalette, expectStatus } = yield* openDrawing(PaletteCases.page);
                yield* openPalette;
                yield* keyboard('1:100{Enter}');
                yield* expectStatus('Log', '1:100');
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
        const { keyboard, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        const rest = getLabels();
        yield* keyboard('scale');
        yield* expectHighlighted('Change scale…');
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.poll(getLabels).toEqual(rest));
    }),
);

it.live(
    'opens a page of commands, by its row or its key, keeps it under a held Backspace, and goes back to the row it left',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keyboard('change{Enter}');
        yield* expectHighlighted('1:50');
        yield* keyboard('x{Backspace>4/}');
        yield* expectHighlighted('1:50');
        yield* keyboard('{Backspace}');
        yield* expectHighlighted('Change scale…');
        yield* Effect.promise(() => expect.element(field).toHaveValue('change'));
        yield* keyboard('{Enter}{ArrowDown}{Enter}');
        yield* expectClosed();
        yield* expectStatus('Log', '1:100');
        yield* pressShortcut('{Shift>}l{/Shift}');
        yield* expectHighlighted('1:50');
    }),
);

it.live(
    'shows what one can do with the highlighted room, and runs it by its key from the field alone',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectFocus, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* pressShortcut('e');
        yield* pressShortcut('{Shift>}h{/Shift}');
        yield* openPalette;
        yield* keyboard('courtyard');
        yield* expectHighlighted('Courtyard');
        assert.deepStrictEqual(getLabels(), ['Courtyard', 'Create room', 'Add room by area']);
        yield* pressShortcut('k');
        yield* expectHighlighted('Open room');
        yield* expectFocus(field);
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* pressShortcut('k');
        yield* expectHighlighted('Courtyard');
        yield* pressShortcut('e');
        yield* expectClosed();
        yield* expectStatus('Log', 'open entrance-hall, rename courtyard');
        yield* openPalette;
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open entrance-hall, rename courtyard, open courtyard');
    }),
);

it.live(
    'leaves a chord that edits text to the field, and runs it on an empty one',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keyboard('find{Enter}');
        yield* expectHighlighted('Entrance hall');
        yield* keyboard('arch');
        yield* expectHighlighted('Archive');
        yield* pressShortcut('{Backspace}');
        yield* Effect.promise(() => expect.element(palette).toBeVisible());
        yield* Effect.promise(() => userEvent.clear(field));
        yield* expectHighlighted('Entrance hall');
        yield* pressShortcut('{Backspace}');
        yield* expectStatus('Log', 'remove entrance-hall');
    }),
);

it.live(
    'says why a command waits, and refuses it by row and by key',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.busy);
        yield* pressShortcut('{Shift>}p{/Shift}');
        yield* openPalette;
        yield* keyboard('publish');
        yield* expectHighlighted('Publish set');
        yield* Effect.promise(() => expect.element(getOption('Publish set')).toHaveAccessibleDescription('Wait for the upload'));
        yield* keyboard('{Enter}');
        yield* pressShortcut('k');
        yield* expectHighlighted('Publish as a draft');
        yield* Effect.promise(() => expect.element(getOption('Publish as a draft')).toHaveAccessibleDescription('Wait for the upload'));
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => expect.element(palette).toBeVisible());
        yield* expectStatus('Log', '');
    }),
);

it.live(
    'hands an unmatched text to the commands that can use it',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keyboard('9 saunas');
        yield* expectHighlighted('Add room by area');
        assert.deepStrictEqual(getLabels(), ['Add room by area']);
        yield* Effect.promise(() => userEvent.fill(field, 'Sauna'));
        yield* Effect.promise(() => expect.element(palette.getByText('No results for “Sauna”').first()).toBeVisible());
        yield* expectHighlighted('Create room');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'create Sauna');
    }),
);

it.live(
    'asks for each value a command needs, says why one is refused, and opens there by the key of the command',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* openDrawing(PaletteCases.page);
        yield* pressShortcut('{Shift>}a{/Shift}');
        yield* Effect.promise(() => expect.element(page.getByRole('textbox', { name: 'Name' })).toHaveFocus());
        yield* keyboard('Sauna{Enter}');
        const area = page.getByRole('textbox', { name: 'Area' });
        yield* Effect.promise(() => expect.element(area).toHaveFocus());
        yield* keyboard('0{Enter}');
        yield* Effect.promise(() => expect.element(area).toHaveAccessibleDescription('Enter an area above zero'));
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* keyboard('{Backspace}12{Enter}');
        yield* expectClosed();
        yield* expectStatus('Log', 'add Sauna of 12');
    }),
);

it.live(
    'stays open for a switch and shows its new state',
    Effect.fnUntraced(function* () {
        const { keyboard, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* Effect.promise(() => expect.element(getOption('Show grid')).toHaveAttribute('aria-checked', 'true'));
        yield* keyboard('grid{Enter}');
        yield* Effect.promise(() => expect.element(getOption('Show grid')).toHaveAttribute('aria-checked', 'false'));
    }),
);

it.live(
    'gives one key to the pane in use, by focus and by press, and puts what that pane offers on top',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Left pane' })));
        yield* pressShortcut('d');
        yield* expectStatus('Log', 'split Left');
        yield* Effect.promise(() => userEvent.click(page.getByRole('region', { name: 'Right' }), { position: { x: 300, y: 4 } }));
        yield* pressShortcut('d');
        yield* expectStatus('Log', 'split Left, split Right');
        yield* openPalette;
        yield* expectHighlighted('Split pane');
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Right' }).getByRole('option', { name: 'Split pane' })).toBeVisible());
    }),
);

it.live(
    'repeats a held key where the command goes on, follows a link, and runs nothing again when its view comes back',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* keyboard('{ArrowRight>3/}');
        yield* expectStatus('Log', 'nudge, nudge, nudge');
        yield* openPalette;
        yield* keyboard('handbook{Enter}');
        yield* Effect.promise(() => expect.poll(() => location.hash).toBe('#handbook'));
        yield* Effect.promise(() => userEvent.dblClick(page.getByRole('button', { name: 'Leave' })));
        yield* openPalette;
        yield* expectStatus('Log', 'nudge, nudge, nudge');
    }),
);

it.live(
    'opens again at any moment of its exit, and leaves the keys of the page to the page',
    Effect.fnUntraced(function* () {
        const { mod, pressShortcut, expectFocus, expectStatus, keyboard, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keyboard('save{Escape}{Escape}');
        yield* pressShortcut('s');
        yield* expectStatus('Log', 'save');
        yield* openPalette;
        yield* Effect.promise(() => expect.element(field).toHaveValue(''));
        yield* expectHighlighted('Save drawing');
        const popup = palette.element();
        yield* Effect.promise(() => expect.poll(() => getComputedStyle(popup).opacity).toBe('1'));
        const exit = Promise.withResolvers<unknown>();
        popup.addEventListener('transitionrun', () => (Object.hasOwn(popup.dataset, 'endingStyle') ? exit.resolve(Promise.allSettled(popup.getAnimations().map(({ finished }) => finished))) : undefined));
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => exit.promise);
        ['keydown', 'keyup'].forEach((type) => {
            document.body.dispatchEvent(new KeyboardEvent(type, { key: 'k', code: 'KeyK', ctrlKey: mod === 'Control', metaKey: mod === 'Meta', bubbles: true, cancelable: true, composed: true }));
        });
        yield* expectFocus(field);
        yield* expectHighlighted('Save drawing');
    }),
);

it.live(
    'stays closed where Escape comes in the moment it appears',
    Effect.fnUntraced(function* () {
        const { pressShortcut } = yield* openDrawing(PaletteCases.page);
        const observer = new MutationObserver(() => {
            const [input] = field.elements();
            (input === document.activeElement ? observer : undefined)?.disconnect();
            (input === document.activeElement ? input : undefined)?.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', bubbles: true, cancelable: true, composed: true }));
        });
        observer.observe(document.body, { subtree: true, childList: true, attributes: true });
        yield* pressShortcut('k');
        yield* expectClosed();
        yield* Effect.promise(() => document.body.animate([], 300).finished);
        assert.deepStrictEqual(palette.elements(), []);
    }),
);

it.live(
    'opens from a button of the page, and gives focus back to it',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openDrawing(PaletteCases.page);
        const button = page.getByRole('button', { name: 'Commands' });
        yield* Effect.promise(() => userEvent.click(button));
        yield* expectFocus(field);
        yield* expectHighlighted('Save drawing');
        yield* keyboard('{Escape}');
        yield* expectClosed();
        yield* expectFocus(button);
    }),
);

it.live(
    'stands in the page, follows what the page offers, and takes focus by its key',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectFocus, keyboard, expectStatus } = yield* openDrawing(PaletteCases.inline);
        yield* Effect.promise(() => expect.element(getOption('Save drawing')).toBeVisible());
        yield* pressShortcut('k');
        yield* expectFocus(field);
        yield* keyboard('scale{Enter}{ArrowDown}{Enter}');
        yield* expectStatus('Log', '1:100');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Leave' })));
        yield* Effect.promise(() => expect.element(getOption('Save drawing')).not.toBeInTheDocument());
    }),
);

it.live(
    'offers what the open dialog offers, and the page again once it closes',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Settings' })));
        yield* pressShortcut('s');
        yield* expectStatus('Log', 'reset');
        yield* openPalette;
        assert.deepStrictEqual(getLabels(), ['Reset settings']);
        yield* keyboard('{Escape}');
        yield* expectClosed();
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(page.getByRole('dialog', { name: 'Settings' })).not.toBeInTheDocument());
        yield* pressShortcut('s');
        yield* expectStatus('Log', 'reset, save');
    }),
);

it.live(
    'asks whoever holds the rows for what is typed, and says so while they load',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.loading);
        yield* openPalette;
        yield* keyboard('publish');
        yield* pressShortcut('k');
        yield* expectHighlighted('Publish as a draft');
        yield* keyboard('{Enter}');
        yield* pressShortcut('k');
        yield* expectHighlighted('Publish set');
        yield* keyboard('{Escape}');
        yield* keyboard('standards{Enter}');
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).toHaveTextContent('Search standards…, Loading'));
        yield* keyboard('919');
        yield* expectHighlighted('DIN 919 joinery');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'standard din');
    }),
);

it.live(
    'says that the results could not be loaded, in place of finding none',
    Effect.fnUntraced(function* () {
        const { keyboard, openPalette } = yield* openDrawing(PaletteCases.failed);
        yield* openPalette;
        yield* keyboard('standards{Enter}');
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).toHaveTextContent('Search standards…, Could not load results'));
        yield* keyboard('mortar');
        yield* Effect.promise(() => expect.element(palette.getByText('Could not load results', { exact: true })).toBeVisible());
        yield* Effect.promise(() => expect.element(palette.getByRole('status')).not.toHaveTextContent('No results'));
    }),
);

it.live(
    'steps past the ends on a fresh press, stops there under a held key, and jumps by group',
    Effect.fnUntraced(function* () {
        const { keyboard, openPalette } = yield* openDrawing(PaletteCases.page);
        yield* openPalette;
        yield* keyboard('{ArrowUp}');
        yield* Effect.promise(() => expect.poll(getHighlightedLabel).toBe(getLabels().at(-1)));
        yield* keyboard('{ArrowDown}');
        yield* expectHighlighted('Save drawing');
        yield* keyboard('{ArrowDown>20/}');
        yield* Effect.promise(() => expect.poll(getHighlightedLabel).toBe(getLabels().at(-1)));
        yield* keyboard('{Home}{Alt>}{ArrowDown}{/Alt}');
        yield* expectHighlighted('Show grid');
        yield* keyboard('{Alt>}{ArrowDown}{/Alt}');
        yield* expectHighlighted('Find room…');
        yield* keyboard('{Alt>}{ArrowUp}{/Alt}');
        yield* expectHighlighted('Show grid');
    }),
);

it.live(
    'follows the pointer, runs on a press, and never gives up the field',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus, openPalette } = yield* openDrawing(PaletteCases.preview);
        yield* openPalette;
        yield* Effect.promise(() => userEvent.hover(getOption('Save drawing')));
        yield* Effect.promise(() => userEvent.hover(getOption('Publish set')));
        yield* expectHighlighted('Publish set');
        yield* Effect.promise(() => expect.element(page.getByRole('complementary', { name: 'Publish set' })).toHaveTextContent('About Publish set'));
        yield* expectFocus(field);
        yield* Effect.promise(() => userEvent.click(getOption('Publish set')));
        yield* expectStatus('Log', 'publish');
    }),
);

it.live(
    'holds ten thousand rooms, draws a hundred, and passes an accessibility scan',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, openPalette } = yield* openDrawing(PaletteCases.many);
        yield* openPalette;
        assert.deepStrictEqual(yield* scanPalette(), []);
        yield* keyboard('find{Enter}');
        yield* expectHighlighted('Room 0');
        assert.strictEqual(getLabels().length, 100);
        yield* keyboard('room 9876');
        yield* expectHighlighted('Room 9876');
        yield* keyboard('{Enter}');
        yield* expectStatus('Log', 'open 9876');
    }),
);
