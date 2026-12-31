import { describe, expect, it } from '@effect/vitest';
import { Clipboard } from '@rasm/testing/web/clipboard';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Schema } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { EditorCases } from '#/text/editor.cases';

// --- [TYPES] ---------------------------------------------------------------------------

const Stroke = Schema.Union([
    Schema.Struct({ held: Schema.Literal(''), key: Schema.Literals(['a', 'b', 'é', ' ', '.']) }),
    Schema.Struct({ held: Schema.Literals(['', 'Shift', 'Mod']), key: Schema.Literals(['{ArrowLeft}', '{ArrowRight}']) }),
    Schema.Struct({ held: Schema.Literals(['', 'Mod']), key: Schema.Literals(['{Backspace}', '{Delete}']) }),
]);

// --- [FIXTURES] ------------------------------------------------------------------------

const field = page.getByRole('textbox', { name: 'Message' });

const focus = Effect.sync(() => field.element().focus());

const open = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    const opened = yield* openCase(state);
    yield* opened.keyboard('{Tab}');
    yield* opened.expectFocus(field);
    return { ...opened, value: (markup: string) => opened.expectStatus('Value', markup), caret: (at: string) => opened.expectStatus('Selection', at) };
});

const carrying = (held: Readonly<Record<string, string>>, files: readonly File[] = []) => {
    const data = new DataTransfer();
    Object.entries(held).forEach(([type, text]) => data.setData(type, text));
    files.forEach((file) => {
        data.items.add(file);
    });
    return data;
};

const paste = (data: DataTransfer) =>
    Effect.sync(() => {
        field.element().dispatchEvent(Object.defineProperty(new ClipboardEvent('paste', { bubbles: true, cancelable: true }), 'clipboardData', { value: data }));
    });

const select = (start: number, end: number) =>
    Effect.sync(() => {
        const nodes = field.element().childNodes;
        getSelection()?.setBaseAndExtent(nodes[0] ?? document, start, nodes[2] ?? document, end);
    });

const shows = (text: string) => Effect.promise(() => expect.poll(() => field.element().textContent).toBe(text));

const times = (key: string, count: number) => Array.replicate(`{${key}}`, count).join('');

const collapseEmptyRange = ({ currentTarget }: KeyboardEvent) => {
    (currentTarget instanceof HTMLTextAreaElement && currentTarget.selectionStart === currentTarget.selectionEnd && currentTarget.selectionDirection === 'backward' ? [currentTarget] : []).forEach((emptied) => {
        emptied.setSelectionRange(emptied.selectionEnd, emptied.selectionEnd);
    });
};

const matches = (area: HTMLTextAreaElement) =>
    Effect.promise(() =>
        vi.waitFor(() => {
            const statuses = ['Value', 'Selection'].map((name) => page.getByRole('status', { name }).element().textContent);

            expect(statuses).toStrictEqual([area.value, `${area.selectionStart}-${area.selectionEnd}`]);
        }),
    );

const typeInBoth = Effect.fnUntraced(function* ({ strokes }: { readonly strokes: readonly (typeof Stroke.Type)[] }) {
    const opened = yield* open(EditorCases.plain);
    const { container, keyboard, mod } = opened;
    const area = document.createElement('textarea');
    const written = strokes.map(({ held, key }) => (held === '' ? key : `{${held === 'Mod' ? mod : held}>}${key}{/${held === 'Mod' ? mod : held}}`)).join('');
    area.wrap = 'off';
    area.addEventListener('keyup', collapseEmptyRange);
    container.append(area);
    yield* keyboard(written);
    area.focus();
    yield* keyboard(written);
    yield* matches(area);
    return opened;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('typing', () => {
    it.live.prop('writes, moves, selects and deletes in a line as a text area does', { strokes: Schema.Array(Stroke).check(Schema.isMinLength(1), Schema.isMaxLength(30)) }, typeInBoth, { arbitrary: { runs: 50 }, timeout: 60_000 });

    it.live(
        'steps before a character that was selected and let go again from the end of its line',
        Effect.fnUntraced(function* () {
            const { caret } = yield* typeInBoth({
                strokes: [
                    { held: '', key: '.' },
                    { held: 'Mod', key: '{ArrowRight}' },
                    { held: 'Shift', key: '{ArrowLeft}' },
                    { held: 'Shift', key: '{ArrowRight}' },
                    { held: '', key: '{ArrowLeft}' },
                ],
            });
            yield* caret('0-0');
        }),
    );

    it.live(
        'goes to both ends of a line, an empty last one included',
        Effect.fnUntraced(function* () {
            const { caret, pressShortcut, keyboard } = yield* open(EditorCases.plain);
            yield* keyboard('ab{Enter}cd{Enter}{Home}');
            yield* caret('6-6');
            yield* keyboard('{End}');
            yield* caret('6-6');
            yield* pressShortcut('{ArrowRight}');
            yield* keyboard('{Shift>}{ArrowLeft}{/Shift}');
            yield* caret('5-6');
            yield* keyboard('{ArrowRight}{ArrowUp}{End}');
            yield* caret('5-5');
            yield* keyboard('{Home}');
            yield* caret('3-3');
        }),
    );

    it.live(
        'is taken back word by word, and put back',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.empty);
            yield* keyboard('plan the roof');
            yield* value('plan the roof');
            yield* pressShortcut('z');
            yield* value('plan the ');
            yield* pressShortcut('z');
            yield* value('plan ');
            yield* pressShortcut('{Shift>}z{/Shift}');
            yield* value('plan the ');
        }),
    );

    it.live(
        'starts a new step where the caret moved',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.empty);
            yield* keyboard('roof{ArrowLeft}{ArrowLeft}xy');
            yield* value('roxyof');
            yield* pressShortcut('z');
            yield* value('roof');
        }),
    );

    it.live(
        'sends on Enter, breaks the line with Shift, and gives the sent text back on undo',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, expectStatus, value } = yield* open(EditorCases.empty);
            yield* keyboard('one{Shift>}{Enter}{/Shift}two');
            yield* value('one\ntwo');
            yield* keyboard('{Enter}');
            yield* expectStatus('Sent', 'one\ntwo');
            yield* value('');
            yield* pressShortcut('z');
            yield* value('one\ntwo');
        }),
    );

    it.live(
        'keeps one line where the field has one',
        Effect.fnUntraced(function* () {
            const { keyboard, expectStatus, value } = yield* open(EditorCases.singleLine);
            yield* paste(carrying({ 'text/plain': 'one\ntwo' }));
            yield* value('one two');
            yield* keyboard(' and a line much longer than its field');

            expect(field.element().scrollLeft).toBeGreaterThan(0);

            yield* keyboard('{Enter}');
            yield* expectStatus('Sent', 'one two and a line much longer than its field');
        }),
    );

    it.live(
        'can be rewritten by its owner without losing the caret or a step',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.empty);
            yield* keyboard('done :tada:');
            yield* value('done 🎉');
            yield* keyboard('!');
            yield* value('done 🎉!');
            yield* pressShortcut('zz');
            yield* value('done :tada:');
        }),
    );

    it.live(
        'keeps the caret, its steps and the changes of its owner on a page busier than the keys',
        Effect.fnUntraced(function* () {
            const { caret, pressShortcut, keyboard, value } = yield* open(EditorCases.busy);
            yield* keyboard('plan');
            yield* value('plan');
            yield* pressShortcut('z');
            yield* value('');
            yield* keyboard('roof{ArrowLeft}{ArrowLeft}xy');
            yield* value('roxyof');
            yield* pressShortcut('z');
            yield* value('roof');
            yield* keyboard('{End} :tada:!');
            yield* value('roof 🎉!');
            yield* caret('8-8');
        }),
    );

    it.live(
        'gives back what its owner refuses, and no step for it',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.limited);
            yield* keyboard('plan');
            yield* value('pla');
            yield* shows('pla');
            yield* keyboard('n');
            yield* shows('pla');
            yield* keyboard('{Backspace}');
            yield* value('pl');
            yield* pressShortcut('zz');
            yield* value('');
            yield* shows('');
        }),
    );

    it.live(
        'changes nothing in a field that is read only',
        Effect.fnUntraced(function* () {
            const { keyboard, value } = yield* open(EditorCases.readOnly);
            yield* keyboard('x{Backspace}');
            yield* paste(carrying({ 'text/plain': 'one' }));
            yield* value('Ask [@Ada](person:ada)');
        }),
    );
});

describe('token', () => {
    it.live(
        'is one step for an arrow',
        Effect.fnUntraced(function* () {
            const { caret, keyboard, value } = yield* open(EditorCases.addressed);
            yield* caret('14-14');
            yield* keyboard(times('ArrowLeft', 9));
            yield* caret('5-5');
            yield* keyboard('{ArrowLeft}');
            yield* caret('4-4');
            yield* keyboard('{ArrowRight}');
            yield* caret('5-5');
            yield* keyboard('{Shift>}{ArrowLeft}{/Shift}');
            yield* caret('4-5');

            expect(field.element().querySelector('[data-selected]')?.textContent).toBe('Ada person');

            yield* keyboard('Bo');
            yield* value('Ask Bo about it');
        }),
    );

    it.live(
        'goes whole by one key from either side, and comes back',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.addressed);
            yield* keyboard(times('ArrowLeft', 9));
            yield* keyboard('{Backspace}');
            yield* value('Ask  about it');
            yield* pressShortcut('z');
            yield* value('Ask [@Ada](person:ada) about it');
            yield* keyboard('{ArrowLeft}{Delete}');
            yield* value('Ask  about it');
        }),
    );

    it.live(
        'keeps text typed on both of its sides',
        Effect.fnUntraced(function* () {
            const { keyboard, value } = yield* open(EditorCases.selecting);
            yield* keyboard('!{ArrowLeft}{ArrowLeft}the ');
            yield* value('Ask the [@Ada](person:ada)!');
        }),
    );

    it.live(
        'is selected before it goes',
        Effect.fnUntraced(function* () {
            const { caret, keyboard, value } = yield* open(EditorCases.selecting);
            yield* keyboard('{Backspace}');
            yield* caret('4-5');
            yield* value('Ask [@Ada](person:ada)');
            yield* keyboard('{Backspace}');
            yield* value('Ask ');
        }),
    );

    it.live(
        'turns back into what was typed, with its suggestions',
        Effect.fnUntraced(function* () {
            const { keyboard, expectStatus, value } = yield* open(EditorCases.reverting);
            yield* keyboard('{Backspace}');
            yield* value('Ask @ada');
            yield* expectStatus('Offered', '*Ada');
        }),
    );

    it.live(
        'travels through the clipboard, and leaves its label to other fields',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, value } = yield* open(EditorCases.addressed);
            yield* select(0, 0);
            yield* Clipboard.cut;
            yield* value(' about it');
            yield* keyboard(times('ArrowRight', 9));
            yield* Clipboard.paste;
            yield* value(' about itAsk [@Ada](person:ada)');
            yield* pressShortcut('z');
            yield* value(' about it');
        }),
    );
});

describe('trigger', () => {
    it.live(
        'offers what fits while it is typed, and puts the choice in its place',
        Effect.fnUntraced(function* () {
            const { pressShortcut, keyboard, expectStatus, value } = yield* open(EditorCases.empty);
            yield* keyboard('Ask @a');
            yield* expectStatus('Offered', '*Ada Alan');
            yield* expectStatus('Query', 'a placed');
            yield* keyboard('{ArrowDown}');
            yield* expectStatus('Offered', 'Ada *Alan');
            yield* keyboard('{Enter>3/}');
            yield* value('Ask [@Alan](person:alan) ');
            yield* expectStatus('Sent', '');
            yield* expectStatus('Query', 'none');
            yield* pressShortcut('z');
            yield* value('Ask @a');
            yield* expectStatus('Query', 'none');
        }),
    );

    it.live(
        'goes on with the same query after a choice with Shift',
        Effect.fnUntraced(function* () {
            const { keyboard, expectStatus, value } = yield* open(EditorCases.empty);
            yield* keyboard('@a');
            yield* expectStatus('Offered', '*Ada Alan');
            yield* keyboard('{Shift>}{Enter}{/Shift}');
            yield* value('[@Ada](person:ada) @a');
            yield* expectStatus('Offered', '*Ada Alan');
            yield* keyboard('{Tab}');
            yield* value('[@Ada](person:ada) [@Ada](person:ada) ');
        }),
    );

    it.live(
        'stays closed after Escape until its sign is typed again, it is asked for, or the field is left',
        Effect.fnUntraced(function* () {
            const { expectFocus, keyboard, expectStatus } = yield* open(EditorCases.empty);
            yield* keyboard('@a');
            yield* expectStatus('Query', 'a placed');
            yield* keyboard('{Escape}');
            yield* expectStatus('Query', 'none');
            yield* expectFocus(field);
            yield* keyboard('l');
            yield* expectStatus('Query', 'none');
            yield* keyboard('{Control>} {/Control}');
            yield* expectStatus('Query', 'al placed');
            yield* keyboard('{Escape}{Backspace}{Backspace}{Backspace}@');
            yield* expectStatus('Query', ' placed');
            yield* keyboard('{Escape}');
            yield* Effect.sync(() => field.element().blur());
            yield* focus;
            yield* keyboard('a');
            yield* expectStatus('Query', 'a placed');
        }),
    );

    it.live(
        'closes when the caret leaves it, and opens for no caret that comes back',
        Effect.fnUntraced(function* () {
            const { keyboard, expectStatus } = yield* open(EditorCases.empty);
            yield* keyboard('x @a');
            yield* expectStatus('Query', 'a placed');
            yield* keyboard(times('ArrowLeft', 3));
            yield* expectStatus('Query', 'none');
            yield* keyboard(times('ArrowRight', 3));
            yield* expectStatus('Selection', '4-4');
            yield* expectStatus('Query', 'none');
        }),
    );

    it.live(
        'opens from a button beside the field, once the field has focus',
        Effect.fnUntraced(function* () {
            const { keyboard, expectStatus } = yield* openCase(EditorCases.empty);
            const mention = Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Mention' })));
            yield* mention;
            yield* expectStatus('Value', '@');
            yield* expectStatus('Query', 'none');
            yield* focus;
            yield* expectStatus('Offered', '*Ada Alan');
            yield* keyboard('{Enter}');
            yield* mention;
            yield* expectStatus('Value', '[@Ada](person:ada) @');
            yield* expectStatus('Offered', '*Ada Alan');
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
