import { CodeBlock } from '@rasm/web-ui/code/block';
import { Array, Effect, Layer, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { codeLayer } from '#/code/layer';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Arrived: { text: Schema.String }, Ended: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const StreamedCode = Html.component({
    name: 'StreamedCode',
    props: Schema.Struct({
        code: Schema.String,
        pieces: Schema.Array(Schema.String),
        language: Schema.String,
        meta: Schema.optionalKey(Schema.String),
        label: Schema.optionalKey(Schema.String),
        lineNumbers: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Natural])),
        streaming: Schema.optionalKey(Schema.Boolean),
        collapsed: Schema.optionalKey(Schema.Struct({ lineCount: Schema.Natural, from: Schema.optionalKey(Schema.Literals(['start', 'end'])) })),
    }),
    model: Schema.Struct({ code: Schema.String, pieces: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ({ props: { code, pieces } }) => ({ code, pieces }),
    update: { Arrived: ($, { text }) => $.set({ code: `${$.model.code}${text}`, pieces: $.model.pieces.slice(1) }), Ended: ($) => $.evolve({ pieces: [] }) },
    view: (h, { code, pieces }) => h.div.children(CodeBlock(h, { ...Struct.omit(h.props, ['code', 'pieces']), code }), h.button.on('click', Message.Arrived({ text: pieces[0] ?? '' })).children('Add')),
});

const source = 'const total = items.reduce((sum, { price }) => sum + price, 0);\n\nexport const label = `Total ${total}`; // [!code highlight]\nconst old = 1; // [!code --]';

const roles = ['/** Sums a cart. */', '@sealed', 'class Cart<T extends Item> extends Map<string, T> {', '    static readonly rate: number = 0x1f;', '    matches = (text: string) => /^a\\d+$/v.test(`${text}\\n`) && this.size > 0 && text !== null;', '}'].join('\n');

const output = ['\u001B[32mpassed\u001B[39m tests/line.test.ts \u001B[2m(12)\u001B[22m', 'Building 10%\rBuilding 100%', '\u001B[1;91mError\u001B[0m at \u001B]8;;https://example.com/log\u001B\\the log\u001B]8;;\u001B\\', '\u001B]8;;javascript:alert(1)\u001B\\not a link\u001B]8;;\u001B\\'].join('\n');

const log = (from: number, count: number) => Array.makeBy(count, (index) => `\u001B[2m${from + index}\u001B[22m step ${from + index}\n`).join('');

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlockCases = Case.make(StreamedCode, {
    source: { props: { code: source, pieces: ['\nlet more = [', '1, 2];'], language: 'typescript', meta: 'title="total.ts"', label: 'total.ts', lineNumbers: 98 }, layer: codeLayer },
    roles: { props: { code: roles, pieces: [], language: 'typescript', label: 'cart.ts' }, layer: codeLayer },
    output: { props: { code: output, pieces: [], language: 'ansi', label: 'Output' }, layer: codeLayer },
    streaming: { props: { code: log(1, 200), pieces: [log(201, 20), log(221, 20), log(241, 20)], language: 'ansi', label: 'Build', streaming: true }, layer: codeLayer },
    flowing: { props: { code: log(1, 215), pieces: Array.makeBy(400, (index) => log(index + 216, 1)), language: 'ansi', label: 'Build', streaming: true }, layer: codeLayer },
    arriving: { props: { code: Array.makeBy(20, (index) => `const value${index} = ${index};\n`).join(''), pieces: ['const text = "ha', 'lf";\n'], language: 'typescript', label: 'values.ts', streaming: true }, layer: codeLayer },
    tail: { props: { code: log(1, 40).trimEnd(), pieces: [], language: 'ansi', label: 'Build', collapsed: { lineCount: 3, from: 'end' } }, layer: codeLayer },
    unnamed: { props: { code: source, pieces: [], language: 'typescript' }, layer: codeLayer },
    failed: {
        props: { code: source, pieces: [], language: 'typescript', label: 'total.ts' },
        layer: Layer.merge(
            codeLayer,
            CodeBlock.CopyText.toLayer(() => Effect.succeed('failed' as const)),
        ),
    },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { BlockCases };
