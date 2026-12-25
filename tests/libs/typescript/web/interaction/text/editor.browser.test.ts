import { describe, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Schema } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { EditorCases } from '#/text/editor.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('textbox', { name: 'Message' });

const focus = Effect.sync(() => field.element().focus());

const open = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    const opened = yield* openCase(state);
    yield* opened.keys('{Tab}');
    yield* opened.focused(field);
    return { ...opened, value: (markup: string) => opened.reads('Value', markup), caret: (at: string) => opened.reads('Selection', at) };
});

const shows = (text: string) => Effect.promise(() => expect.poll(() => field.element().textContent).toBe(text));

const times = (key: string, count: number) => Array.replicate(`{${key}}`, count).join('');

const select = (start: number, end: number) =>
    Effect.sync(() => {
        const nodes = field.element().childNodes;
        getSelection()?.setBaseAndExtent(nodes[0] ?? document, start, nodes[2] ?? document, end);
    });

const Stroke = Schema.Union([
    Schema.Struct({ held: Schema.Literal(''), key: Schema.Literals(['a', 'b', 'é', ' ', '.']) }),
    Schema.Struct({ held: Schema.Literals(['', 'Shift', 'Mod']), key: Schema.Literals(['{ArrowLeft}', '{ArrowRight}']) }),
    Schema.Struct({ held: Schema.Literals(['', 'Mod']), key: Schema.Literals(['{Backspace}', '{Delete}']) }),
]);

const matches = (area: HTMLTextAreaElement) =>
    Effect.promise(() =>
        vi.waitFor(() => {
            const statuses = ['Value', 'Selection'].map((name) => page.getByRole('status', { name }).element().textContent);

            expect(statuses).toStrictEqual([area.value, `${area.selectionStart}-${area.selectionEnd}`]);
        }),
    );

const paste = (data: DataTransfer) =>
    Effect.sync(() => {
        field.element().dispatchEvent(Object.defineProperty(new ClipboardEvent('paste', { bubbles: true, cancelable: true }), 'clipboardData', { value: data }));
    });

const carrying = (held: Readonly<Record<string, string>>, files: readonly File[] = []) => {
    const data = new DataTransfer();
    Object.entries(held).forEach(([type, text]) => data.setData(type, text));
    files.forEach((file) => {
        data.items.add(file);
    });
    return data;
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('typing', () => {
    it.live.prop(
        'writes, moves, selects and deletes in a line as a text area does',
        { strokes: Schema.Array(Stroke).check(Schema.isMinLength(1), Schema.isMaxLength(30)) },
        Effect.fnUntraced(function* ({ strokes }) {
            const { container, keys, mod } = yield* open(EditorCases.plain);
            const area = document.createElement('textarea');
            const written = strokes.map(({ held, key }) => (held === '' ? key : `{${held === 'Mod' ? mod : held}>}${key}{/${held === 'Mod' ? mod : held}}`)).join('');
            area.wrap = 'off';
            container.append(area);
            yield* keys(written);
            area.focus();
            yield* keys(written);
            yield* matches(area);
        }),
        { arbitrary: { runs: 50 }, timeout: 60_000 },
    );

    it.live(
        'goes to both ends of a line, an empty last one included',
        Effect.fnUntraced(function* () {
            const { caret, chord, keys } = yield* open(EditorCases.plain);
            yield* keys('ab{Enter}cd{Enter}{Home}');
            yield* caret('6-6');
            yield* keys('{End}');
            yield* caret('6-6');
            yield* chord('{ArrowRight}');
            yield* keys('{Shift>}{ArrowLeft}{/Shift}');
            yield* caret('5-6');
            yield* keys('{ArrowRight}{ArrowUp}{End}');
            yield* caret('5-5');
            yield* keys('{Home}');
            yield* caret('3-3');
        }),
    );

    it.live(
        'is taken back word by word, and put back',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.empty);
            yield* keys('plan the roof');
            yield* value('plan the roof');
            yield* chord('z');
            yield* value('plan the ');
            yield* chord('z');
            yield* value('plan ');
            yield* chord('{Shift>}z{/Shift}');
            yield* value('plan the ');
        }),
    );

    it.live(
        'starts a new step where the caret moved',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.empty);
            yield* keys('roof{ArrowLeft}{ArrowLeft}xy');
            yield* value('roxyof');
            yield* chord('z');
            yield* value('roof');
        }),
    );

    it.live(
        'sends on Enter, breaks the line with Shift, and gives the sent text back on undo',
        Effect.fnUntraced(function* () {
            const { chord, keys, reads, value } = yield* open(EditorCases.empty);
            yield* keys('one{Shift>}{Enter}{/Shift}two');
            yield* value('one\ntwo');
            yield* keys('{Enter}');
            yield* reads('Sent', 'one\ntwo');
            yield* value('');
            yield* chord('z');
            yield* value('one\ntwo');
        }),
    );

    it.live(
        'keeps one line where the field has one',
        Effect.fnUntraced(function* () {
            const { keys, reads, value } = yield* open(EditorCases.singleLine);
            yield* paste(carrying({ 'text/plain': 'one\ntwo' }));
            yield* value('one two');
            yield* keys(' and a line much longer than its field');

            expect(field.element().scrollLeft).toBeGreaterThan(0);

            yield* keys('{Enter}');
            yield* reads('Sent', 'one two and a line much longer than its field');
        }),
    );

    it.live(
        'can be rewritten by its owner without losing the caret or a step',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.empty);
            yield* keys('done :tada:');
            yield* value('done 🎉');
            yield* keys('!');
            yield* value('done 🎉!');
            yield* chord('zz');
            yield* value('done :tada:');
        }),
    );

    it.live(
        'keeps the caret, its steps and the changes of its owner on a page busier than the keys',
        Effect.fnUntraced(function* () {
            const { caret, chord, keys, value } = yield* open(EditorCases.busy);
            yield* keys('plan');
            yield* value('plan');
            yield* chord('z');
            yield* value('');
            yield* keys('roof{ArrowLeft}{ArrowLeft}xy');
            yield* value('roxyof');
            yield* chord('z');
            yield* value('roof');
            yield* keys('{End} :tada:!');
            yield* value('roof 🎉!');
            yield* caret('8-8');
        }),
    );

    it.live(
        'gives back what its owner refuses, and no step for it',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.limited);
            yield* keys('plan');
            yield* value('pla');
            yield* shows('pla');
            yield* keys('n');
            yield* shows('pla');
            yield* keys('{Backspace}');
            yield* value('pl');
            yield* chord('zz');
            yield* value('');
            yield* shows('');
        }),
    );

    it.live(
        'changes nothing in a field that is read only',
        Effect.fnUntraced(function* () {
            const { keys, value } = yield* open(EditorCases.readOnly);
            yield* keys('x{Backspace}');
            yield* paste(carrying({ 'text/plain': 'one' }));
            yield* value('Ask [@Ada](person:ada)');
        }),
    );
});

describe('token', () => {
    it.live(
        'is one step for an arrow',
        Effect.fnUntraced(function* () {
            const { caret, keys, value } = yield* open(EditorCases.addressed);
            yield* caret('14-14');
            yield* keys(times('ArrowLeft', 9));
            yield* caret('5-5');
            yield* keys('{ArrowLeft}');
            yield* caret('4-4');
            yield* keys('{ArrowRight}');
            yield* caret('5-5');
            yield* keys('{Shift>}{ArrowLeft}{/Shift}');
            yield* caret('4-5');

            expect(field.element().querySelector('[data-selected]')?.textContent).toBe('Ada person');

            yield* keys('Bo');
            yield* value('Ask Bo about it');
        }),
    );

    it.live(
        'goes whole by one key from either side, and comes back',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.addressed);
            yield* keys(times('ArrowLeft', 9));
            yield* keys('{Backspace}');
            yield* value('Ask  about it');
            yield* chord('z');
            yield* value('Ask [@Ada](person:ada) about it');
            yield* keys('{ArrowLeft}{Delete}');
            yield* value('Ask  about it');
        }),
    );

    it.live(
        'keeps text typed on both of its sides',
        Effect.fnUntraced(function* () {
            const { keys, value } = yield* open(EditorCases.selecting);
            yield* keys('!{ArrowLeft}{ArrowLeft}the ');
            yield* value('Ask the [@Ada](person:ada)!');
        }),
    );

    it.live(
        'is selected before it goes',
        Effect.fnUntraced(function* () {
            const { caret, keys, value } = yield* open(EditorCases.selecting);
            yield* keys('{Backspace}');
            yield* caret('4-5');
            yield* value('Ask [@Ada](person:ada)');
            yield* keys('{Backspace}');
            yield* value('Ask ');
        }),
    );

    it.live(
        'turns back into what was typed, with its suggestions',
        Effect.fnUntraced(function* () {
            const { keys, reads, value } = yield* open(EditorCases.reverting);
            yield* keys('{Backspace}');
            yield* value('Ask @ada');
            yield* reads('Offered', '*Ada');
        }),
    );

    it.live(
        'travels through the clipboard, and leaves its label to other fields',
        Effect.fnUntraced(function* () {
            const { chord, keys, value } = yield* open(EditorCases.addressed);
            yield* select(0, 0);
            yield* Effect.promise(() => userEvent.cut());
            yield* value(' about it');
            yield* keys(times('ArrowRight', 9));
            yield* Effect.promise(() => userEvent.paste());
            yield* value(' about itAsk [@Ada](person:ada)');
            yield* chord('z');
            yield* value(' about it');
        }),
    );
});

describe('trigger', () => {
    it.live(
        'offers what fits while it is typed, and puts the choice in its place',
        Effect.fnUntraced(function* () {
            const { chord, keys, reads, value } = yield* open(EditorCases.empty);
            yield* keys('Ask @a');
            yield* reads('Offered', '*Ada Alan');
            yield* reads('Query', 'a placed');
            yield* keys('{ArrowDown}');
            yield* reads('Offered', 'Ada *Alan');
            yield* keys('{Enter>3/}');
            yield* value('Ask [@Alan](person:alan) ');
            yield* reads('Sent', '');
            yield* reads('Query', 'none');
            yield* chord('z');
            yield* value('Ask @a');
            yield* reads('Query', 'none');
        }),
    );

    it.live(
        'goes on with the same query after a choice with Shift',
        Effect.fnUntraced(function* () {
            const { keys, reads, value } = yield* open(EditorCases.empty);
            yield* keys('@a');
            yield* reads('Offered', '*Ada Alan');
            yield* keys('{Shift>}{Enter}{/Shift}');
            yield* value('[@Ada](person:ada) @a');
            yield* reads('Offered', '*Ada Alan');
            yield* keys('{Tab}');
            yield* value('[@Ada](person:ada) [@Ada](person:ada) ');
        }),
    );

    it.live(
        'stays closed after Escape until its sign is typed again, it is asked for, or the field is left',
        Effect.fnUntraced(function* () {
            const { focused, keys, reads } = yield* open(EditorCases.empty);
            yield* keys('@a');
            yield* reads('Query', 'a placed');
            yield* keys('{Escape}');
            yield* reads('Query', 'none');
            yield* focused(field);
            yield* keys('l');
            yield* reads('Query', 'none');
            yield* keys('{Control>} {/Control}');
            yield* reads('Query', 'al placed');
            yield* keys('{Escape}{Backspace}{Backspace}{Backspace}@');
            yield* reads('Query', ' placed');
            yield* keys('{Escape}');
            yield* Effect.sync(() => field.element().blur());
            yield* focus;
            yield* keys('a');
            yield* reads('Query', 'a placed');
        }),
    );

    it.live(
        'closes when the caret leaves it, and opens for no caret that comes back',
        Effect.fnUntraced(function* () {
            const { keys, reads } = yield* open(EditorCases.empty);
            yield* keys('x @a');
            yield* reads('Query', 'a placed');
            yield* keys(times('ArrowLeft', 3));
            yield* reads('Query', 'none');
            yield* keys(times('ArrowRight', 3));
            yield* reads('Selection', '4-4');
            yield* reads('Query', 'none');
        }),
    );

    it.live(
        'opens from a button beside the field, once the field has focus',
        Effect.fnUntraced(function* () {
            const { keys, reads } = yield* openCase(EditorCases.empty);
            const mention = Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Mention' })));
            yield* mention;
            yield* reads('Value', '@');
            yield* reads('Query', 'none');
            yield* focus;
            yield* reads('Offered', '*Ada Alan');
            yield* keys('{Enter}');
            yield* mention;
            yield* reads('Value', '[@Ada](person:ada) @');
            yield* reads('Offered', '*Ada Alan');
        }),
    );
});

it.live(
    'hands over what its owner takes, and leaves a picture nobody takes',
    Effect.fnUntraced(function* () {
        const { value } = yield* open(EditorCases.receiving);
        yield* paste(carrying({ 'application/x.sheet': 'A-101', 'text/plain': 'First floor' }));
        yield* value('See [@A-101](sheet:A-101)');
        yield* paste(carrying({}, [new File(['x'], 'roof.png', { type: 'image/png' })]));
        yield* value('See [@A-101](sheet:A-101)[@roof.png](file:roof.png)');
    }),
);

it.live(
    'has no accessibility fault with a token in it',
    Effect.fnUntraced(function* () {
        yield* open(EditorCases.addressed);
        const found = yield* Effect.promise(() => scanAccessibility(field.element()));

        expect(found).toStrictEqual([]);
    }),
);
