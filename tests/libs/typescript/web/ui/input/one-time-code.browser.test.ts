import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Clipboard } from '@rasm/testing/web/clipboard';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Schema, Struct } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { OneTimeCodeCases } from '#/input/one-time-code.cases';

// --- [TYPES] ---------------------------------------------------------------------------

interface TextLine {
    readonly text: string;
    readonly caret: number;
    readonly isAllSelected?: boolean;
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [PAGE]

const slot = (position: number) => page.getByRole('textbox', { name: `Verification code ${position} of`, exact: false });

const getSlots = () =>
    page
        .getByRole('textbox', { name: 'Verification code', exact: false })
        .elements()
        .filter((element) => element instanceof HTMLInputElement);

const clickSlot = (position: number) => Effect.promise(() => userEvent.click(slot(position)));

const clickButton = (name: string) =>
    Effect.sync(() =>
        page
            .getByRole('button', { name })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true })),
    );

const startCheck = Effect.andThen(clickButton('Check'), nextFrame);

const pasteAt = Effect.fnUntraced(function* (text: string, position: number) {
    const textarea = yield* attachElement('textarea');
    yield* Effect.sync(() => {
        textarea.setRangeText(text);
        textarea.select();
    });
    yield* Clipboard.copy;
    yield* clickSlot(position);
    yield* Clipboard.paste;
});

const writeValue = (field: HTMLInputElement, text: string) => {
    field.focus();
    field.setRangeText(text, 0, field.value.length);
    field.dispatchEvent(new Event('input', { bubbles: true }));
    field.dispatchEvent(new Event('change', { bubbles: true }));
};

const assertPresent = <A>(value: A | null | undefined): A => value ?? assert.fail('no such element');

// --- [MODEL]

const moveCaret =
    (offset: number) =>
    ({ text, caret }: TextLine): TextLine => ({ text, caret: caret + offset });

const typeDigit =
    (digit: string) =>
    ({ text, caret, isAllSelected = false }: TextLine): TextLine =>
        isAllSelected ? { text: digit, caret: 1 } : { text: text.slice(0, caret) + digit + text.slice(caret + 1), caret: caret + 1 };

const keyEffects = {
    '4': typeDigit('4'),
    '8': typeDigit('8'),
    '{Backspace}': ({ text, caret, isAllSelected = false }) => (isAllSelected ? { text: '', caret: 0 } : { text: caret < text.length ? text.slice(0, caret) + text.slice(caret + 1) : text.slice(0, -1), caret: caret - 1 }),
    '{Delete}': ({ text, caret, isAllSelected = false }) => (isAllSelected ? { text: '', caret: 0 } : { text: text.slice(0, caret) + text.slice(caret + 1), caret }),
    '{ArrowLeft}': moveCaret(-1),
    '{ArrowRight}': moveCaret(1),
    '{Home}': moveCaret(-6),
    '{End}': moveCaret(6),
    '{Mod>}a{/Mod}': ({ text, caret }) => ({ text, caret, isAllSelected: true }),
} satisfies Readonly<Record<string, (line: TextLine) => TextLine>>;

const pressKey = (line: TextLine, key: keyof typeof keyEffects): TextLine => {
    const next: TextLine = keyEffects[key](line);
    return { ...next, caret: Math.min(Math.max(next.caret, 0), next.text.length, 5) };
};

// --- [TESTS] ---------------------------------------------------------------------------

[1, 2, 3, 4].forEach((part) => {
    it.live.prop(
        `edits as one line of text does, under any run of keys however quick, part ${part}`,
        { pressedKeys: Schema.NonEmptyArray(Schema.Literals(Struct.keys(keyEffects))) },
        Effect.fnUntraced(function* ({ pressedKeys }) {
            const { mod, keyboard, expectStatus, expectFocus } = yield* openCase(OneTimeCodeCases.partial);
            const { text, caret } = pressedKeys.reduce(pressKey, { text: '12', caret: 2 });
            yield* clickSlot(3);
            yield* keyboard(pressedKeys.join('').replaceAll('Mod', mod));
            yield* expectStatus('Code', text);
            yield* expectFocus(slot(caret + 1));
        }),
        { arbitrary: { runs: 5, size: 60 } },
    );
});

it.live.each([
    { source: 'Your 2FA code is 482913.', description: 'a sentence with another digit' },
    { source: 'In the next 10 minutes, use 482 913', description: 'a code in two words behind a number' },
    { source: 'G-482913 is your code', description: 'a prefix and a dash' },
    { source: '2026-12-25, code:482-913', description: 'a date before the code' },
    { source: 'کد شما ۴۸۲۹۱۳ است', description: 'Persian digits' },
    { source: 'Code: 𝟰𝟴𝟮𝟵𝟭𝟯', description: 'digits of a bold font' },
])('finds the code in $description', ({ source }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(OneTimeCodeCases.empty);
        yield* pasteAt(source, 1);
        yield* expectStatus('Completed', '482913');
    }),
);

it.live.each([
    { state: OneTimeCodeCases.serial, source: 'abcd-EF12-gh34', expected: 'ABCDEF12GH34', description: 'the groups of a serial' },
    { state: OneTimeCodeCases.recovery, source: 'Google code: ab12cd', expected: 'AB12CD', description: 'the word that holds a digit' },
])('reads $description in the case its field accepts', ({ state, source, expected }) =>
    Effect.gen(function* () {
        const opened = yield* openCase(state);
        yield* pasteAt(source, 1);
        yield* opened.expectStatus('Completed', expected);
    }),
);

it.live(
    'puts a part of a code from its place on, and a whole one in place of all, telling of the same code twice',
    Effect.fnUntraced(function* () {
        const { expectStatus, expectFocus } = yield* openCase(OneTimeCodeCases.complete);
        yield* pasteAt('98', 3);
        yield* expectStatus('Code', '129856');
        yield* pasteAt('314159', 4);
        yield* pasteAt('314159', 2);
        yield* expectStatus('Completed', '129856 | 314159 | 314159');
        yield* expectFocus(slot(6));
    }),
);

it.live(
    'shows the whole code selected, and cuts it',
    Effect.fnUntraced(function* () {
        const { pressShortcut, expectStatus } = yield* openCase(OneTimeCodeCases.complete);
        const textarea = yield* attachElement('textarea');
        const { backgroundColor } = getComputedStyle(assertPresent(getSlots()[5]));
        yield* clickSlot(2);
        yield* pressShortcut('a');
        assert.notStrictEqual(getComputedStyle(assertPresent(getSlots()[5])).backgroundColor, backgroundColor);
        yield* Clipboard.cut;
        yield* expectStatus('Code', '');
        yield* Effect.sync(() => textarea.focus());
        yield* Clipboard.paste;
        yield* Effect.promise(() => expect.poll(() => textarea.value).toBe('123456'));
    }),
);

it.live(
    'folds a digit of another script, and keeps the digit a refused textarea was typed on',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(OneTimeCodeCases.partial);
        yield* clickSlot(3);
        yield* keyboard('۷');
        yield* expectStatus('Code', '127');
        yield* clickSlot(1);
        yield* keyboard('x9');
        yield* expectStatus('Code', '927');
    }),
);

it.live.each([
    { description: 'a phone fills the slot behind digits already typed', state: OneTimeCodeCases.partial, firstSlot: 2, texts: ['482913'], pause: Effect.void },
    { description: 'a phone fills the code at the moment a digit is typed', state: OneTimeCodeCases.partial, firstSlot: 2, texts: ['4', '482913'], pause: Effect.void },
    { description: 'a manager writes the whole code into every slot at once', state: OneTimeCodeCases.empty, firstSlot: 0, texts: Array.replicate('482913', 6), pause: Effect.void },
    { description: 'a manager writes the whole code into one slot after another', state: OneTimeCodeCases.empty, firstSlot: 0, texts: Array.replicate('482913', 6), pause: nextFrame },
    { description: 'a manager writes one character into each slot at once', state: OneTimeCodeCases.empty, firstSlot: 0, texts: [...'482913'], pause: Effect.void },
    { description: 'a manager writes one character into one slot after another', state: OneTimeCodeCases.empty, firstSlot: 0, texts: [...'482913'], pause: nextFrame },
])('completes once where $description', ({ state, firstSlot, texts, pause }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(state);
        yield* clickSlot(firstSlot + 1);
        yield* Effect.forEach(
            Array.zip(getSlots().slice(firstSlot), texts),
            ([field, text]) =>
                Effect.andThen(
                    Effect.sync(() => writeValue(field, text)),
                    pause,
                ),
            { discard: true },
        );
        yield* expectStatus('Code', '482913');
        yield* expectStatus('Completed', '482913');
    }),
);

it.live(
    'keeps its focus through a check, and begins anew once the code is refused, each time',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, expectFocus } = yield* openCase(OneTimeCodeCases.complete);
        yield* clickSlot(6);
        yield* startCheck;
        yield* keyboard('9');
        yield* clickButton('Refuse');
        yield* expectFocus(slot(6));
        yield* expectStatus('Code', '123456');
        yield* keyboard('{ArrowLeft}');
        yield* startCheck;
        yield* clickButton('Refuse');
        yield* keyboard('314159');
        yield* expectStatus('Completed', '314159');
        yield* startCheck;
        yield* clickButton('Refuse');
        yield* keyboard('7');
        yield* expectStatus('Code', '7');
        yield* expectFocus(slot(2));
    }),
);

it.live.each([
    { arrival: 'Tab', state: OneTimeCodeCases.complete, enterField: Effect.promise(() => userEvent.keyboard('{Tab}')), expected: '7' },
    { arrival: 'a click', state: OneTimeCodeCases.complete, enterField: clickSlot(3), expected: '127456' },
    { arrival: 'a double click', state: OneTimeCodeCases.complete, enterField: Effect.promise(() => userEvent.dblClick(slot(3))), expected: '7' },
    { arrival: 'Tab into an unfinished code', state: OneTimeCodeCases.partial, enterField: Effect.promise(() => userEvent.keyboard('{Tab}')), expected: '127' },
])('types 7 after $arrival and holds $expected', ({ state, enterField, expected }) =>
    Effect.gen(function* () {
        const { keyboard, expectStatus } = yield* openCase(state);
        yield* enterField;
        yield* keyboard('7');
        yield* expectStatus('Code', expected);
    }),
);

it.live.each([
    { description: 'six places', state: OneTimeCodeCases.empty, width: 320, rows: 1, code: '482913' },
    { description: 'six places', state: OneTimeCodeCases.empty, width: 900, rows: 1, code: '482913' },
    { description: 'a serial of three groups', state: OneTimeCodeCases.serial, width: 320, rows: 3, code: 'AB12CD34EF56' },
    { description: 'a serial of three groups', state: OneTimeCodeCases.serial, width: 900, rows: 1, code: 'AB12CD34EF56' },
])('stands in $rows row(s) for $description on a page $width px wide, with a field of its own for a password manager behind the last', ({ state, width, rows, code }) =>
    Effect.gen(function* () {
        const { container, expectStatus } = yield* openCase(state, { width, style: 'padding: 16px; overflow-x: auto; box-sizing: border-box' });
        const boxes = getSlots().map((element) => element.getBoundingClientRect());
        const target = assertPresent(container.querySelector<HTMLInputElement>('input[aria-hidden]'));
        const { left, top, width: targetWidth, height } = target.getBoundingClientRect();
        assert.strictEqual(container.scrollWidth, container.clientWidth);
        assert.lengthOf(Array.dedupe(boxes.map((box) => Math.round(box.top))), rows);
        assert.isAtLeast(Math.round(left), Math.round(assertPresent(boxes.at(-1)).right));
        assert.isAtLeast(Number.parseFloat(getComputedStyle(assertPresent(getSlots()[0])).fontSize), 16);
        assert.strictEqual(document.elementFromPoint(left + targetWidth / 2, top + height / 2), target);
        yield* Effect.sync(() => writeValue(target, code));
        yield* expectStatus('Completed', code);
    }),
);

it.live(
    'reads from left to right in a Persian region, with its places in Persian',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(OneTimeCodeCases.persian);
        assert.isBelow(assertPresent(getSlots()[0]).getBoundingClientRect().left, assertPresent(getSlots()[1]).getBoundingClientRect().left);
        yield* Effect.promise(() => userEvent.click(assertPresent(getSlots()[2])));
        yield* keyboard('{ArrowLeft}');
        yield* expectFocus(page.getByRole('textbox', { name: 'Verification code ۲ از ۶' }));
    }),
);

it.live(
    'is one named group with its note and its error, and holds no fault a scan finds',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(OneTimeCodeCases.complete);
        yield* clickButton('Refuse');
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Verification code' })).toBeVisible());
        yield* Effect.promise(() => expect.element(slot(6)).toHaveAccessibleDescription('Sent to your phone That code has expired'));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);
