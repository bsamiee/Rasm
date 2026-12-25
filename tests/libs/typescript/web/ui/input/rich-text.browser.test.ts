import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Formatter, Schema } from 'effect';
import { Markdown } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';
import { RichTextCases } from '#/input/rich-text.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const editor = page.getByRole('textbox', { name: 'Notes' });

const format = (name: string) => page.getByRole('button', { name, exact: true });

const click = (name: string) => Effect.promise(() => userEvent.click(format(name)));

const pressed = (name: string, is: boolean) => Effect.promise(() => expect.element(format(name)).toHaveAttribute('aria-pressed', `${is}`));

const type = (text: string) => Effect.promise(() => userEvent.type(editor, text));

const decodeValue = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.toEncoded(Markdown.Document)));

const shows = (html: string) =>
    Effect.promise(() =>
        expect
            .poll(() =>
                editor
                    .element()
                    .innerHTML.replaceAll(/ (?:dir|class|data-[\w\-]+)="[^"]*"/gv, '')
                    .replaceAll(/<br>(?=<\/)/gv, ''),
            )
            .toBe(html),
    );

const paste = (types: Readonly<Record<string, string>>) =>
    Effect.sync(() => {
        const data = new DataTransfer();
        Object.entries(types).forEach(([kind, value]) => data.setData(kind, value));
        const event = new ClipboardEvent('paste', { bubbles: true, cancelable: true });
        Object.defineProperty(event, 'clipboardData', { value: data });
        editor.element().dispatchEvent(event);
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps every block and mark of a document it was given, also those it cannot edit',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(RichTextCases.whole);
        yield* Effect.promise(() => userEvent.click(editor.getByRole('heading')));
        yield* Effect.promise(() => userEvent.keyboard('{End}!'));
        const { blocks } = decodeValue(page.getByRole('status', { name: 'Value' }).element().textContent);
        yield* reads('Value', Formatter.formatJson({ blocks: [{ _tag: 'Heading', level: 3, content: [{ _tag: 'Text', value: 'Walls!' }] }, ...blocks.slice(1)] }));
    }),
);

it.live(
    'formats a selection from its bar without taking focus, says what is on, and undoes it',
    Effect.fnUntraced(function* () {
        const { keys, focused } = yield* openCase(RichTextCases.empty);
        yield* type('Dry wall');
        yield* keys('{Shift>}{ArrowLeft}{ArrowLeft}{ArrowLeft}{ArrowLeft}{/Shift}');
        yield* click('Bold');
        yield* shows('<p>Dry <strong>wall</strong></p>');
        yield* pressed('Bold', true);
        yield* focused(editor);
        yield* click('Italic');
        yield* shows('<p>Dry <strong><em>wall</em></strong></p>');
        yield* click('Clear formatting');
        yield* shows('<p>Dry wall</p>');
        yield* pressed('Bold', false);
        yield* click('Heading');
        yield* shows('<h2>Dry wall</h2>');
        yield* click('Heading');
        yield* click('Quote');
        yield* shows('<blockquote><p>Dry wall</p></blockquote>');
        yield* pressed('Quote', true);
    }),
);

it.live(
    'turns typed signs into blocks, and goes from one kind of list to the other',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(RichTextCases.empty);
        yield* type('- Measure{Enter}Cut');
        yield* shows('<ul><li><p>Measure</p></li><li><p>Cut</p></li></ul>');
        yield* click('Numbered list');
        yield* shows('<ol><li><p>Measure</p></li><li><p>Cut</p></li></ol>');
        yield* keys('{Enter}{Enter}# Level');
        yield* shows('<ol><li><p>Measure</p></li><li><p>Cut</p></li></ol><h1>Level</h1>');
    }),
);

it.live(
    'keeps the caret and what was typed when the value changes from outside, and reports a change once it is left',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(RichTextCases.empty);
        yield* Effect.promise(() => expect.element(editor).toHaveAttribute('aria-placeholder', 'Write something'));
        yield* type('Wall');
        yield* reads('Committed', '0');
        page.getByRole('button', { name: 'Import' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* shows('<p>Imported</p><p>Wall</p>');
        yield* keys('s');
        yield* shows('<p>Imported</p><p>Walls</p>');
        yield* keys('{Tab}');
        yield* reads('Committed', '1');
    }),
);

it.live(
    'links a selection to a pasted address, and drops an address that runs a script',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(RichTextCases.empty);
        yield* type('Wall');
        yield* keys('{Shift>}{ArrowLeft}{ArrowLeft}{ArrowLeft}{ArrowLeft}{/Shift}');
        yield* paste({ 'text/plain': 'https://example.com/wall' });
        yield* shows('<p><a href="https://example.com/wall">Wall</a></p>');
        yield* keys('{End}');
        yield* paste({ 'text/plain': 'x', 'text/html': '<a href="javascript:alert(1)">x</a><b>y</b>' });
        yield* shows('<p><a href="https://example.com/wall">Wall</a>x<strong>y</strong></p>');
    }),
);

it.live(
    'is named, described and refused to a screen reader, and passes the accessibility rules',
    Effect.fnUntraced(function* () {
        yield* openCase(RichTextCases.refused);
        yield* Effect.promise(() => expect.element(editor).toHaveAttribute('aria-description', 'Shown on the sheet. Notes are too long'));
        yield* Effect.promise(() => expect.element(editor).toHaveAttribute('aria-invalid', 'true'));

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);
    }),
);
