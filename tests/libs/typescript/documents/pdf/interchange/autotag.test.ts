import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { type PDFPage, rgb } from '@libpdf/core';
import { autotag } from '@rasm/pdf/interchange/autotag';
import { StructureElement } from '@rasm/pdf/interchange/structure-element';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Option, Struct } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const OPTIONS = { resolution: 144, languages: [new Intl.Locale('en')] };

const row = (index: number) => Box.make({ x: 120, y: 116 + 48 * index, width: 600, height: 40 });

const line = (text: string, index: number) => [Recognition.Line.make({ confidence: 1, words: [Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(row(index)) })] })] as const;

const cell = (text: string, index: number, header: boolean) => Recognition.Cell.make({ row: index - 3, column: 0, rowSpan: 1, columnSpan: 2, header, bounds: row(index), lines: line(text, index) });

const { Block } = Recognition;

const BLOCKS = [
    Block.cases.Heading.make({ level: 4, lines: line('Title', 0) }),
    Block.cases.Heading.make({ level: 6, lines: line('Section', 1) }),
    Block.cases.List.make({ items: [line('Item', 2)] }),
    Block.cases.Table.make({ cells: [cell('Head', 3, true), cell('Cell', 4, false)] }),
    Block.cases.Artifact.make({ lines: line('Footer', 5) }),
];

const recognizing = (blocks: Recognition['blocks']) => Effect.provideService(Recognizer, { recognize: (raster) => Effect.succeed(Recognition.make({ ...Struct.omit(raster, ['data']), rotation: 0, blocks })) });

const picture = (width: number, height: number, bottom: number) => `q ${width} 0 0 ${height} 72 ${bottom} cm BI /W 1 /H 1 /CS /G /BPC 8 /F /AHx ID 80> EI Q`;

const markedContent = (mcid: number) => StructureElement.Content.make({ page: 0, mcid, stream: Option.none() });

const element = StructureElement.of;

const TREE = element('Document', [
    element('H1', [markedContent(0)]),
    element('H2', [markedContent(1)]),
    element('L', [element('LI', [element('LBody', [markedContent(2)])])]),
    element('Table', [element('TR', [element('TH', [markedContent(3)], { attributes: [{ owner: 'Table', values: { Scope: StructureElement.Name.make({ name: 'Column' }), ColSpan: 2 } }] })]), element('TR', [element('TD', [markedContent(4)], { attributes: [{ owner: 'Table', values: { ColSpan: 2 } }] })])]),
]);

// --- [TESTS] ---------------------------------------------------------------------------

describe('autotagging', () => {
    it.effect.each([
        { name: 'the text it holds', page: { lines: ['Title', 'Section', 'Item', 'Head', 'Cell', 'Footer'] }, leading: [] },
        { name: 'the text recognized in its scan', page: { draw: (page: PDFPage) => page.drawRectangle({ x: 0, y: 0, width: 612, height: 792, color: rgb(1, 1, 1) }) }, leading: [['Artifact', undefined]] },
    ])(
        'tags a page once by $name, with heading levels that skip none',
        Effect.fnUntraced(function* ({ page, leading }) {
            const document = yield* samplePdf(page);
            const passes = yield* recognizing(BLOCKS)(Effect.all([autotag(document, OPTIONS), autotag(document, OPTIONS)]));
            yield* readWithQpdf(document);
            const content = yield* document.use('content', (pdf) => pdf.findPage(0).get('Contents').readStream().asString());
            assert.deepStrictEqual(passes, [
                { pages: [0], undescribed: [] },
                { pages: [], undescribed: [] },
            ]);
            assertSome(yield* StructureElement.read(document), [TREE]);
            assert.deepStrictEqual(
                Array.fromIterable(content.matchAll(/\/(?<tag>\w+)\s+(?:<<\s*\/MCID\s+(?<mcid>\d+)\s*>>\s*BDC|BMC)/gv)).map(({ groups }) => [groups?.['tag'], groups?.['mcid']]),
                [...leading, ['H1', '0'], ['H2', '1'], ['LBody', '2'], ['TH', '3'], ['TD', '4'], ['Artifact', undefined]],
            );
        }),
    );

    it.effect(
        'tags pictures as figures where they stand, described by the text in them, and leaves out one behind the text',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('content', (pdf) => {
                const text = (words: string, bottom: number) => `BT /F0 12 Tf 72 ${bottom} Td (${words}) Tj ET`;
                pdf.findPage(0).put('Resources', { Font: { F0: pdf.addObject({ Type: 'Font', Subtype: 'Type1', BaseFont: 'Helvetica' }) } });
                pdf.findPage(0).put('Contents', pdf.addStream([picture(468, 760, 16), picture(200, 100, 492), picture(200, 100, 292), text('Title', 720), text('Closing', 200)].join('\n'), {}));
            });
            const answer = yield* recognizing([Block.cases.Heading.make({ level: 1, lines: line('Title', 0) }), Block.cases.Figure.make({ lines: line('Plan', 7) })])(autotag(document, OPTIONS));
            assertSome(yield* StructureElement.read(document), [element('Document', [element('H1', [markedContent(2)]), element('Figure', [markedContent(0)], { alt: Option.some('Plan') }), element('Figure', [markedContent(1)]), element('P', [markedContent(3)])])]);
            assert.deepStrictEqual(answer, { pages: [0], undescribed: [0] });
        }),
    );

    it.effect(
        'refuses a page whose marked content never opens',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('content', (pdf) => {
                pdf.findPage(0).put('Contents', pdf.addStream('EMC', {}));
            });
            const { reason } = yield* Effect.flip(recognizing(BLOCKS)(autotag(document, OPTIONS)));
            assert.deepStrictEqual(reason, { _tag: 'Malformed' });
        }),
    );
});
