import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Formatter, Schema } from 'effect';
import { Markdown } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';
import { RichTextCases } from '#/input/rich-text.cases';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeValue = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.toEncoded(Markdown.Document)));

// --- [FIXTURES] ------------------------------------------------------------------------

const editor = page.getByRole('textbox', { name: 'Notes' });
const format = (name: string) => page.getByRole('button', { name, exact: true });

const click = (name: string) => Effect.promise(() => userEvent.click(format(name)));
const type = (text: string) => Effect.promise(() => userEvent.type(editor, text));

const paste = (types: Readonly<Record<string, string>>) =>
    Effect.sync(() => {
        const data = new DataTransfer();
        Object.entries(types).forEach(([kind, value]) => data.setData(kind, value));
        const event = new ClipboardEvent('paste', { bubbles: true, cancelable: true });
        Object.defineProperty(event, 'clipboardData', { value: data });
        editor.element().dispatchEvent(event);
    });

const pressed = (name: string, is: boolean) => Effect.promise(() => expect.element(format(name)).toHaveAttribute('aria-pressed', `${is}`));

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

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps every block and mark of a document it was given, also those it cannot edit',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(RichTextCases.whole);
        yield* Effect.promise(() => userEvent.click(editor.getByRole('heading')));
        yield* Effect.promise(() => userEvent.keyboard('{End}!'));
        const { blocks } = decodeValue(page.getByRole('status', { name: 'Value' }).element().textContent);
        yield* expectStatus('Value', Formatter.formatJson({ blocks: [{ _tag: 'Heading', level: 3, content: [{ _tag: 'Text', value: 'Walls!' }] }, ...blocks.slice(1)] }));
    }),
);

it.live(
    'formats a selection from its bar without taking focus, says what is on, and undoes it',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(RichTextCases.empty);
        yield* type('Dry wall');
        yield* keyboard('{Shift>}{ArrowLeft}{ArrowLeft}{ArrowLeft}{ArrowLeft}{/Shift}');
        yield* click('Bold');
        yield* shows('<p>Dry <strong>wall</strong></p>');
        yield* pressed('Bold', true);
        yield* expectFocus(editor);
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
        const { keyboard } = yield* openCase(RichTextCases.empty);
        yield* type('- Measure{Enter}Cut');
        yield* shows('<ul><li><p>Measure</p></li><li><p>Cut</p></li></ul>');
        yield* click('Numbered list');
        yield* shows('<ol><li><p>Measure</p></li><li><p>Cut</p></li></ol>');
        yield* keyboard('{Enter}{Enter}# Level');
        yield* shows('<ol><li><p>Measure</p></li><li><p>Cut</p></li></ol><h1>Level</h1>');
    }),
);

it.live(
    'keeps the caret and what was typed when the value changes from outside, and reports a change once it is left',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(RichTextCases.empty);
        yield* Effect.promise(() => expect.element(editor).toHaveAttribute('aria-placeholder', 'Write something'));
        yield* type('Wall');
        yield* expectStatus('Committed', '0');
        page.getByRole('button', { name: 'Import' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* shows('<p>Imported</p><p>Wall</p>');
        yield* keyboard('s');
        yield* shows('<p>Imported</p><p>Walls</p>');
        yield* keyboard('{Tab}');
        yield* expectStatus('Committed', '1');
    }),
);

it.live(
    'links a selection to a pasted address, and drops an address that runs a script',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(RichTextCases.empty);
        yield* type('Wall');
        yield* keyboard('{Shift>}{ArrowLeft}{ArrowLeft}{ArrowLeft}{ArrowLeft}{/Shift}');
        yield* paste({ 'text/plain': 'https://example.com/wall' });
        yield* shows('<p><a href="https://example.com/wall">Wall</a></p>');
        yield* keyboard('{End}');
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
