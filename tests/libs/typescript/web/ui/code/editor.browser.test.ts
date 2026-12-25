import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, MutableRef } from 'effect';
import { expect } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { EditorCases } from '#/code/editor.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const code = 'const a = 1;\nconst b = {\n    c: a,\n};';

const waitUntil = (read: () => unknown, expected: unknown) => Effect.promise(() => expect.poll(read, { timeout: 15_000 }).toEqual(expected));

const click = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const pane = (name: string) => page.getByRole('textbox', { name });

const mod = navigator.platform.startsWith('Mac') ? 'Meta' : 'Control';

const open = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    const opened = yield* openCase(state);
    yield* waitUntil(() => [opened.container.querySelector('.cm-content') !== null, opened.container.querySelector('textarea')], [true, null]);
    return {
        ...opened,
        pressShortcut: (text: string) => opened.keyboard(`{${mod}>}${text}{/${mod}}`),
        text: (expected: string) => opened.expectStatus('Text', expected),
        end: (name: string) =>
            Effect.andThen(
                Effect.promise(() => userEvent.click(pane(name))),
                opened.keyboard(`{${mod}>}{End}{/${mod}}`),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'takes over the text and the caret of the field a person was typing in',
    Effect.fnUntraced(function* () {
        const { container, keyboard, expectStatus } = yield* openCase(EditorCases.limited);
        const field = container.querySelector('textarea');
        field?.focus();
        field?.setSelectionRange(1, 1);
        yield* waitUntil(() => container.querySelector('.cm-content') === document.activeElement, true);
        yield* keyboard('X');
        yield* expectStatus('Text', 'aXbc');
    }),
);

it.live(
    'colors what is typed, marks lines that are not saved, folds by indentation and names itself',
    Effect.fnUntraced(function* () {
        const { container, end, keyboard, text } = yield* open(EditorCases.code);
        yield* waitUntil(() => container.querySelector(".cm-line [data-syntax='keyword']")?.textContent.trim(), 'const');
        yield* waitUntil(() => container.querySelectorAll('.cm-changes .cm-inserted').length, 1);
        yield* end('Left');
        yield* keyboard('{Enter}let d = "x";');
        yield* text(`${code}\nlet d = "x";`);
        yield* waitUntil(() => [...container.querySelectorAll(".cm-line [data-syntax='string']")].map(({ textContent }) => textContent).join(''), '"x"');

        yield* Effect.promise(() => userEvent.click(page.getByTitle('Fold line').first()));
        yield* waitUntil(() => container.querySelector('.cm-content')?.textContent.includes('c: a'), false);
    }),
);

it.live(
    'names each pane from the moment it stands on the page',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(EditorCases.panes);
        const names = MutableRef.make<readonly (string | null)[]>([]);
        const observer = new MutationObserver(() => {
            MutableRef.update(names, Array.appendAll([...container.querySelectorAll('.cm-content')].map((content) => content.getAttribute('aria-label'))));
        });
        observer.observe(container, { subtree: true, childList: true });
        yield* waitUntil(() => container.querySelectorAll('.cm-content').length, 2);
        observer.disconnect();

        assert.sameMembers(Array.dedupe(MutableRef.get(names)), ['Left', 'Right']);
    }),
);

it.live(
    'keeps one history over two panes, a pane taken away and a text given from outside',
    Effect.fnUntraced(function* () {
        const { pressShortcut, end, keyboard, text } = yield* open(EditorCases.panes);
        yield* end('Left');
        yield* keyboard('1');
        yield* text(`${code}1`);
        yield* end('Right');
        yield* keyboard('2');
        yield* text(`${code}12`);
        yield* click('Give');
        yield* text(`${code}12\nlet given = 1;`);
        yield* click('Toggle');
        yield* waitUntil(() => document.querySelector('.cm-content'), null);
        yield* click('Toggle');
        yield* waitUntil(() => document.querySelectorAll('.cm-content').length, 2);
        yield* Effect.promise(() => userEvent.click(pane('Left')));
        yield* pressShortcut('z');
        yield* text(`${code}12`);
        yield* pressShortcut('z');
        yield* text(`${code}1`);
        yield* pressShortcut('z');
        yield* text(code);
    }),
);

it.live(
    'puts back an edit its owner refuses, with the caret where it was',
    Effect.fnUntraced(function* () {
        const { container, end, keyboard, text } = yield* open(EditorCases.limited);
        yield* end('Left');
        yield* keyboard('de');
        yield* text('abcde');
        yield* keyboard('{ArrowLeft}{ArrowLeft}X');
        yield* waitUntil(() => container.querySelector('.cm-line')?.textContent, 'abcde');
        yield* keyboard('{Backspace}');
        yield* text('abde');
    }),
);

it.live(
    'keeps the line breaks of a file from Windows, and tells where the caret stands in it after each key',
    Effect.fnUntraced(function* () {
        const { end, expectStatus, keyboard, text } = yield* open(EditorCases.windows);
        yield* end('Left');
        yield* keyboard('{Enter}x');
        yield* text('let a;\r\nlet b;\r\nx');
        yield* expectStatus('Caret', '3:2, 17');
    }),
);

it.live(
    'goes on with a list in Markdown, and makes the words selected bold and plain again',
    Effect.fnUntraced(function* () {
        const { pressShortcut, end, keyboard, text } = yield* open(EditorCases.prose);
        yield* end('Left');
        yield* keyboard('{Enter}two');
        yield* text('- one\n- two');
        yield* keyboard('{Shift>}{ArrowLeft>3/}{/Shift}');
        yield* pressShortcut('b');
        yield* text('- one\n- **two**');
        yield* pressShortcut('b');
        yield* text('- one\n- two');
    }),
);

it.live(
    'lets a keyboard out by Escape and Tab, and keeps the first Escape from what stands around it',
    Effect.fnUntraced(function* () {
        const { end, expectFocus, recordEvents, keyboard, text } = yield* open(EditorCases.code);
        const pressed = yield* recordEvents('keydown');
        const escapes = () =>
            pressed()
                .filter(({ key }) => key === 'Escape')
                .map(({ defaultPrevented }) => defaultPrevented);
        yield* end('Left');
        yield* keyboard('{Escape}{Tab}');
        yield* expectFocus(page.getByRole('button', { name: 'Toggle' }));
        yield* text(code);
        yield* end('Left');
        yield* keyboard('{Escape}{Escape}');

        assert.deepStrictEqual(escapes(), [true, true, false]);
    }),
);
