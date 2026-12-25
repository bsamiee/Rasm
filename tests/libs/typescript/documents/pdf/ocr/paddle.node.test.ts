import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { assert, describe, it, vi } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { Paddle } from '@rasm/pdf/ocr/paddle';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Option, Schema } from 'effect';
import { type DocumentBlock, type DocumentItem, type DocumentPageResult, PaddleOcrService, type RecognitionResult, type TableCell } from 'ppu-paddle-ocr';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const DOCUMENT = join(dirname(createRequire(import.meta.url).resolve('ppu-paddle-ocr')), 'core', 'document');

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeServices = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ options: Schema.Struct({ document: Schema.Struct({ scripts: Schema.Array(Schema.String) }) }) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const textBlock = (text: string, box: { readonly x: number; readonly y: number; readonly width: number; readonly height: number }) => ({ box, text, lines: [[{ kind: 'text' as const, text, box, confidence: 1 }]] });

const recognize = Effect.fnUntraced(function* (page: Pick<DocumentPageResult, 'blocks'> & Partial<DocumentPageResult>, languages: readonly Intl.Locale[] = []) {
    const initialize = vi.spyOn(PaddleOcrService.prototype, 'initialize').mockResolvedValue();
    const destroy = vi.spyOn(PaddleOcrService.prototype, 'destroy').mockResolvedValue();
    vi.spyOn(PaddleOcrService.prototype, 'recognizeDocumentPage').mockResolvedValue({ rotation: 0, skew: 0, markdown: '', text: '', textSource: 'ocr', ...page });
    yield* Effect.addFinalizer(() => Effect.sync(vi.restoreAllMocks));
    const recognition = yield* Recognizer.use((recognizer) => recognizer.recognize(Raster.make({ data: new Uint8ClampedArray(4 * 200 * 200), width: 200, height: 200, x: 0, y: 0, resolution: { x: 72, y: 72 } }), { languages })).pipe(
        Effect.provide(Paddle.layer({ model: { detection: '', recognition: '', charactersDictionary: '', layout: '' } })),
    );
    return { recognition, started: initialize.mock.contexts, stopped: destroy.mock.contexts };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('Paddle recognition', () => {
    it.effect(
        'names each kind of block by its role on the page',
        Effect.fnUntraced(function* () {
            const box = { x: 10, y: 10, width: 80, height: 20 };
            const { recognition } = yield* recognize({
                blocks: [
                    { type: 'text', label: 'header', ...textBlock('Header', box) },
                    { type: 'text', label: 'text', ...textBlock('Body', box) },
                    { type: 'heading', label: 'doc_title', level: 2, textHeight: 20, ...textBlock('Title', box) },
                    { type: 'code', label: 'algorithm', code: 'x=1', ...textBlock('x=1', box) },
                    { type: 'figure', label: 'image', ...textBlock('Caption', box) },
                    { type: 'formula', label: 'display_formula', box, text: 'E=mc^2', latex: 'E=mc^2', confidence: 1 },
                    { type: 'table', label: 'table', box, text: 'Cell', html: '', confidence: 1, cells: [{ row: 1, column: 2, rowSpan: 1, columnSpan: 3, header: true, ...textBlock('Cell', box) }] },
                ],
            });
            assert.deepStrictEqual(
                recognition.blocks.map(({ _tag }) => _tag),
                ['Artifact', 'Paragraph', 'Heading', 'Code', 'Figure', 'Formula', 'Table'],
            );
            assert.containSubset(recognition.blocks, [
                { _tag: 'Heading', level: 2 },
                { _tag: 'Formula', latex: Option.some('E=mc^2') },
                { _tag: 'Table', cells: [{ row: 1, column: 2, columnSpan: 3, header: true, bounds: Box.make(box) }] },
            ]);
            assert.deepStrictEqual(
                recognition.words.map(({ text }) => text),
                ['Header', 'Body', 'Title', 'x=1', 'Caption', 'E=mc^2', 'Cell'],
            );
        }),
    );

    it.effect(
        'divides a line into words by the share of its graphemes',
        Effect.fnUntraced(function* () {
            const { recognition } = yield* recognize({ blocks: [{ type: 'text', label: 'text', ...textBlock('Total 99', { x: 12, y: 175, width: 80, height: 18 }) }] });
            assert.deepStrictEqual(
                recognition.words.map(({ text, quad }) => [text, quad.bounds]),
                [
                    ['Total', Box.make({ x: 12, y: 175, width: 50, height: 18 })],
                    ['99', Box.make({ x: 72, y: 175, width: 20, height: 18 })],
                ],
            );
        }),
    );

    it.effect.each([
        { language: 'zh', words: ['他', '说', '「今天', '天气', '很好」，', 'iPhone', '手机', 'E=mc^2'], text: '他说「今天天气很好」，iPhone手机 E=mc^2', query: '天天气很' },
        { language: 'ja', words: ['東京タワー', 'に', '行く。'], text: '東京タワーに行く。', query: 'ワーに行' },
        { language: 'th', words: ['ภาษา', 'ไทย', 'ง่าย'], text: 'ภาษาไทยง่าย', query: 'ไทยง่าย' },
    ])(
        'gives each word of a line in $language a box of its own and writes the line without spaces it never had',
        Effect.fnUntraced(function* ({ language, words, text, query }) {
            const box = Box.make({ x: 10, y: 40, width: 180, height: 12 });
            const { recognition } = yield* recognize({ blocks: [{ type: 'text', label: 'text', ...textBlock(text, box) }] }, [new Intl.Locale(language)]);
            const document = yield* samplePdf({ width: 200, height: 200 });
            const layout = yield* Effect.flatMap(document.page(0), (page) => Effect.andThen(recognition.write(page), TextLayout.of(page)));
            assert.deepStrictEqual(
                recognition.words.map((word) => word.text),
                words,
            );
            assert.closeTo(
                recognition.words.reduce((width, { quad }) => width + quad.bounds.width, 0),
                box.width * (1 - (text.split(' ').length - 1) / Recognition.graphemes(text).length),
                1e-9,
            );
            assert.deepStrictEqual([recognition.text.trim(), layout.text.trim(), layout.search(query).length], [text, text, 1]);
        }),
    );

    it.effect.each([
        { name: 'a page lying a quarter turn clockwise', rotation: 90, skew: 0, box: { x: 40, y: 50, width: 20, height: 100 }, upperLeft: { x: 60, y: 50 }, upperRight: { x: 60, y: 150 }, lowerLeft: { x: 40, y: 50 } },
        {
            name: 'a 100 by 20 line tilted by 30 degrees',
            rotation: 0,
            skew: 30,
            box: { x: 0, y: 0, width: 100 * Math.cos(Math.PI / 6) + 10, height: 50 + 20 * Math.cos(Math.PI / 6) },
            upperLeft: { x: 10, y: 0 },
            upperRight: { x: 10 + 100 * Math.cos(Math.PI / 6), y: 50 },
            lowerLeft: { x: 0, y: 20 * Math.cos(Math.PI / 6) },
        },
        { name: 'a line whose tilt of 45 degrees leaves its size unknown', rotation: 0, skew: 45, box: { x: 0, y: 0, width: 100, height: 20 }, upperLeft: { x: 0, y: 0 }, upperRight: { x: 100, y: 0 }, lowerLeft: { x: 0, y: 20 } },
    ] as const)(
        'places the corners of $name',
        Effect.fnUntraced(function* ({ rotation, skew, box, ...corners }) {
            const { recognition } = yield* recognize({ rotation, skew, blocks: [{ type: 'text', label: 'text', ...textBlock('Line', box) }] });
            const [word] = recognition.words;
            assert.isDefined(word);
            assert.closeTo(Point.distance(word.quad.upperLeft, Point.make(corners.upperLeft)), 0, 1e-9);
            assert.closeTo(Point.distance(word.quad.upperRight, Point.make(corners.upperRight)), 0, 1e-9);
            assert.closeTo(Point.distance(word.quad.lowerLeft, Point.make(corners.lowerLeft)), 0, 1e-9);
        }),
    );

    it.effect(
        'reads languages with the models of their scripts, one service for a set of them, and stops every service it starts',
        Effect.fnUntraced(function* () {
            const { started, stopped } = yield* recognize({ blocks: [] }, [new Intl.Locale('ar'), new Intl.Locale('he'), new Intl.Locale('fa')]);
            assert.deepStrictEqual(
                (yield* decodeServices(started)).map(({ options }) => options.document.scripts),
                [[], ['hebrew', 'v5-arabic-mobile']],
            );
            assert.sameMembers(stopped, started);
        }),
    );
});

describe('ppu-paddle-ocr patch', () => {
    it('moves the lines of a table cell with the cell', async () => {
        const { fillCells, moveBlock } = await vi.importActual<{ readonly fillCells: (slots: readonly Omit<TableCell, 'text' | 'lines'>[], items: readonly DocumentItem[]) => TableCell[]; readonly moveBlock: (block: DocumentBlock, move: (box: DocumentItem['box']) => DocumentItem['box']) => DocumentBlock }>(
            join(DOCUMENT, 'assemble.js'),
        );
        const item = { kind: 'text' as const, text: 'Amount', box: { x: 15, y: 25, width: 60, height: 18 }, confidence: 1 };
        const box = { x: 10, y: 20, width: 100, height: 40 };
        const cells = fillCells([{ row: 0, column: 0, rowSpan: 1, columnSpan: 1, header: true, box }], [item]);
        const shiftedTable = moveBlock({ type: 'table', label: 'table', box, text: 'Amount', cells, html: '', confidence: 1 }, (from) => ({ ...from, x: from.x + 100, y: from.y + 200 }));
        assert.containSubset(shiftedTable, { cells: [{ text: 'Amount', box: { x: 110, y: 220 }, lines: [[{ ...item, box: { x: 115, y: 225, width: 60, height: 18 } }]] }] });
    });

    it.for([
        {
            name: 'takes Arabic words from the Arabic reader and digits from the default one',
            item: { text: 'aaaa 123 bbbb', confidence: 0.85, positions: [0.05, 0.1, 0.15, 0.2, 0.3, 0.42, 0.5, 0.58, 0.68, 0.78, 0.84, 0.9, 0.95] },
            reading: { text: 'ريبك 1 ددعلا', confidence: 0.94, positions: [0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 0.68, 0.74, 0.8, 0.86, 0.91, 0.96] },
            characters: ['ا', 'ل', 'ع', 'د', 'ك', 'ب', 'ي', 'ر', '1', '2', '3', 'a', 'b'],
            expected: 'العدد 123 كبير',
        },
        { name: 'keeps Latin text a surer Arabic reader misreads', item: { text: 'Hello 42', confidence: 0.9 }, reading: { text: 'xyxyx 42', confidence: 0.99 }, characters: ['ا', 'x', 'y', 'z'], expected: 'Hello 42' },
    ])('$name', async ({ item, reading, characters, expected }) => {
        const { readWithScripts } = await vi.importActual<{
            readonly readWithScripts: (canvas: object, items: readonly RecognitionResult[], readers: readonly { readonly characters: readonly string[]; readonly read: () => Promise<readonly RecognitionResult[]> }[], dictionary: readonly string[], hooks: object) => Promise<readonly RecognitionResult[]>;
        }>(join(DOCUMENT, 'script-choice.js'));
        const box = { x: 0, y: 0, width: 200, height: 24 };
        const merged = await readWithScripts({}, [{ ...item, box }], [{ characters, read: () => Promise.resolve([{ ...reading, box }]) }], Array.from('abxyzHelo1234 '), {});
        assert.deepStrictEqual(
            merged.map(({ text }) => text),
            [expected],
        );
    });
});
