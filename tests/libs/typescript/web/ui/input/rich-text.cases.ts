import { InputRichText } from '@rasm/web-ui/input/rich-text';
import { Localized } from '@rasm/web-ui/localized';
import { Formatter, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, Markdown } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Edited: { value: Markdown.Document }, Committed: { value: Markdown.Document }, Imported: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(Markdown.Document);

// --- [FIXTURES] ------------------------------------------------------------------------

const paragraph = (...content: readonly Markdown.Inline[]): Markdown.Block => ({ _tag: 'Paragraph', content });
const text = (value: string): Markdown.Inline => ({ _tag: 'Text', value });

const whole: Markdown.Document = {
    blocks: [
        { _tag: 'Heading', level: 3, content: [text('Walls')] },
        paragraph(
            text('Use '),
            { _tag: 'Strong', content: [text('dry '), { _tag: 'Emphasis', content: [text('lined')] }] },
            text(' walls, '),
            { _tag: 'Link', url: 'https://example.com/walls', title: Option.some('Walls'), content: [text('see '), { _tag: 'InlineCode', value: 'W-1' }] },
            { _tag: 'HardBreak' },
            { _tag: 'InlineIsland', name: 'underline', attributes: {}, content: [{ _tag: 'Strikethrough', content: [text('or not')] }] },
        ),
        {
            _tag: 'List',
            isOrdered: true,
            startNumber: Option.some(4),
            items: [
                { _tag: 'ListItem', checked: Option.some(true), blocks: [paragraph(text('Measure')), { _tag: 'List', isOrdered: false, startNumber: Option.none(), items: [{ _tag: 'ListItem', checked: Option.none(), blocks: [paragraph(text('Twice'))] }] }] },
                { _tag: 'ListItem', checked: Option.none(), blocks: [paragraph(text('Cut'))] },
            ],
        },
        { _tag: 'Blockquote', blocks: [paragraph(text('Level first'))] },
        { _tag: 'CodeBlock', language: Option.some('ts'), meta: Option.none(), value: 'const a = 1;\n' },
        { _tag: 'ThematicBreak' },
        { _tag: 'Table', alignments: ['None'], headerRow: { _tag: 'TableRow', cells: [{ _tag: 'TableCell', content: [text('Layer')] }] }, bodyRows: [] },
        paragraph({ _tag: 'Image', url: '/wall.png', alt: 'Section', title: Option.none() }, text('End')),
    ],
};

const Notes = Html.component({ name: 'Notes', props: Schema.Struct({ value: Schema.NullOr(Markdown.Document), refused: Schema.Boolean }), model: Schema.Struct({ value: Schema.NullOr(Markdown.Document), commits: Schema.Int }), message: Message, reads: Localized.reads }).make({
    init: ({ props: { value } }) => ({ value, commits: 0 }),
    update: { Edited: ($, { value }) => $.evolve({ value }), Committed: ($) => $.evolve({ commits: $.model.commits + 1 }), Imported: ($) => $.evolve({ value: { blocks: [paragraph(text('Imported')), ...($.model.value?.blocks ?? [])] } }) },
    view: (h, { value, commits }) =>
        h.main.children(
            InputRichText(h, {
                label: 'Notes',
                description: 'Shown on the sheet',
                placeholder: 'Write something',
                value,
                errors: h.props.refused ? ['Notes are too long'] : [],
                formats: ['bold', 'italic', 'underline', 'heading', 'bullets', 'numbers', 'quote', 'clear'],
                onUpdate: (next) => Message.Edited({ value: next }),
                onCommit: (next) => Message.Committed({ value: next }),
            }),
            h.button.on('click', Message.Imported()).children('Import'),
            h.output.attr('aria-label', 'Value').children(value === null ? '' : Formatter.formatJson(encode(value))),
            h.output.attr('aria-label', 'Committed').children(`${commits}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RichTextCases = Case.make(Notes, { empty: { props: { value: null, refused: false } }, refused: { props: { value: null, refused: true } }, whole: { props: { value: whole, refused: false } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RichTextCases };
