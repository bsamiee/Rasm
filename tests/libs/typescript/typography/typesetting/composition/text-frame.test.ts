import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { TextFrame } from '@rasm/typesetting/composition/text-frame';
import { Drawing } from '@rasm/typesetting/drawing';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Option, Predicate, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const LATIN_FACE = FontLoader.use((loader) =>
    loader.open(
        sampleFont({
            glyphs: [
                { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                { name: 'A', unicode: 0x41, advance: 500, right: 500, top: 700 },
            ],
        }),
    ),
);
const KEEP = ParagraphStyle.Keep.make({ lines: { _tag: 'None' } });
const FREE = ParagraphStyle.make({ keep: KEEP });

const paragraphOf = ({ words, style = FREE }: { readonly words: number; readonly style?: ParagraphStyle }) => {
    const text = Array.replicate('AA', words).join(' ');
    return Effect.flatMap(LATIN_FACE, (face) => Paragraph.of(text, { families: [[face]], character: { size: 10 }, paragraph: style }));
};

const setting = ({ width = 30, height = 30, y = 0, gap = 0, ...options }: Partial<Pick<Box, 'width' | 'height' | 'y'>> & Omit<(typeof TextFrame.Options)['Encoded'], 'box'> = {}) => ({ box: Box.make({ x: 0, y, width, height }), gap, ...options });

const column = (x: number, baselines: readonly number[], { paragraph = 0, index = 0 }: Partial<Pick<TextFrame['columns'][number]['lines'][number], 'paragraph' | 'index'>> = {}) => ({ x, lines: baselines.map((baseline, offset) => ({ paragraph, index: index + offset, baseline })) });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('TextFrame', (methods) => {
    const twoColumns = setting({ width: 70, columns: 2, gap: 10 });
    const grid = setting({ height: 40, grid: { increment: 12, start: 10 } });
    const starts = [twoColumns, setting({ y: 100, width: 70, columns: 2, gap: 10 })] as const;
    methods.effect.each([
        {
            layout: 'threads overflow from a full frame into the next frame of the thread',
            paragraphs: [{ words: 8 }],
            thread: [setting({ y: 100 }), setting({ y: 200 })],
            expected: [{ columns: [column(0, [108, 118, 128])], overflow: Option.some({ paragraph: 0, index: 3 }) }, { columns: [column(0, [208], { index: 3 })] }],
        },
        { layout: 'fills columns left to right in a left-to-right paragraph', paragraphs: [{ words: 8 }], thread: [twoColumns], expected: [{ columns: [column(0, [8, 18, 28]), column(40, [8], { index: 3 })] }] },
        { layout: 'fills columns right to left in a right-to-left paragraph', paragraphs: [{ words: 8, style: ParagraphStyle.make({ direction: Option.some('RTL'), keep: KEEP }) }], thread: [twoColumns], expected: [{ columns: [column(40, [8, 18, 28]), column(0, [8], { index: 3 })] }] },
        { layout: 'leaves the last column empty when an unbalanced frame holds every line in the first', paragraphs: [{ words: 8 }], thread: [setting({ width: 70, height: 100, columns: 2, gap: 10 })], expected: [{ columns: [column(0, [8, 18, 28, 38]), column(40, [])] }] },
        { layout: 'splits lines evenly across balanced columns', paragraphs: [{ words: 8 }], thread: [setting({ width: 70, height: 100, columns: 2, gap: 10, balance: true })], expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18], { index: 2 })] }] },
        {
            layout: 'moves a line to the next column to keep two widow lines together',
            paragraphs: [{ words: 8, style: ParagraphStyle.make({ keep: { ...KEEP, lines: { _tag: 'Ends', start: 1, end: 2 } } }) }],
            thread: [twoColumns],
            expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18], { index: 2 })], violations: [{ paragraph: 0, index: 2, reason: 'widow', isMoved: true }] }],
        },
        {
            layout: 'moves a paragraph start to the next column to avoid an orphan line',
            paragraphs: [{ words: 4 }, { words: 8, style: ParagraphStyle.make({ keep: { ...KEEP, lines: { _tag: 'Ends', start: 2, end: 1 } } }) }],
            thread: [twoColumns],
            expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18, 28], { paragraph: 1 })], overflow: Option.some({ paragraph: 1, index: 3 }), violations: [{ paragraph: 1, index: 0, reason: 'orphan', isMoved: true }] }],
        },
        { layout: 'snaps every line of a grid-aligned paragraph to the baseline grid', paragraphs: [{ words: 6, style: ParagraphStyle.make({ keep: KEEP, grid: 'all' }) }], thread: [grid], expected: [{ columns: [column(0, [10, 22, 34])] }] },
        { layout: 'snaps only the first line of a first-line grid paragraph to the baseline grid', paragraphs: [{ words: 6, style: ParagraphStyle.make({ keep: KEEP, grid: 'first' }) }], thread: [grid], expected: [{ columns: [column(0, [10, 20, 30])] }] },
        { layout: 'ignores the baseline grid for a paragraph outside the grid', paragraphs: [{ words: 6 }], thread: [grid], expected: [{ columns: [column(0, [8, 18, 28])] }] },
        { layout: 'sets the first baseline at the font ascent', paragraphs: [{ words: 4 }], thread: [setting({ height: 40 })], expected: [{ columns: [column(0, [8, 18])] }] },
        { layout: 'sets the first baseline one line height down', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, firstBaseline: 'leading' })], expected: [{ columns: [column(0, [10, 20])] }] },
        { layout: 'sets the first baseline at a fixed offset', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, firstBaseline: 24 })], expected: [{ columns: [column(0, [24, 34])] }] },
        { layout: 'lowers the first baseline to the frame minimum above the font ascent', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, minimumFirstBaseline: 15 })], expected: [{ columns: [column(0, [15, 25])] }] },
        { layout: 'aligns the last baseline to the frame bottom', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, verticalJustification: 'bottom' })], expected: [{ columns: [column(0, [30, 40])] }] },
        {
            layout: 'lets a paragraph starting anywhere follow the previous one in its column',
            paragraphs: [{ words: 1 }, { words: 1 }],
            thread: starts,
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 1, index: 0, baseline: 18 },
                            ],
                        },
                        column(40, []),
                    ],
                },
                { columns: [column(0, []), column(40, [])] },
            ],
        },
        {
            layout: 'starts a column-start paragraph in the next column',
            paragraphs: [
                { words: 1, style: ParagraphStyle.make({ keep: { ...KEEP, start: 'column' } }) },
                { words: 1, style: ParagraphStyle.make({ keep: { ...KEEP, start: 'column' } }) },
            ],
            thread: starts,
            expected: [{ columns: [column(0, [8]), column(40, [8], { paragraph: 1 })] }, { columns: [column(0, []), column(40, [])] }],
        },
        {
            layout: 'starts a frame-start paragraph in the next frame',
            paragraphs: [
                { words: 1, style: ParagraphStyle.make({ keep: { ...KEEP, start: 'frame' } }) },
                { words: 1, style: ParagraphStyle.make({ keep: { ...KEEP, start: 'frame' } }) },
            ],
            thread: starts,
            expected: [{ columns: [column(0, [8]), column(40, [])], overflow: Option.some({ paragraph: 1, index: 0 }) }, { columns: [column(0, [108], { paragraph: 1 }), column(40, [])] }],
        },
    ] as const)(
        '$layout',
        Effect.fnUntraced(function* ({ paragraphs, thread, expected }, testContext) {
            const frames = TextFrame.of(yield* Effect.all(Array.map(paragraphs, paragraphOf)), thread);
            testContext
                .expect(frames.map(({ columns, overflow, violations }) => ({ columns: columns.map(({ box, lines }) => ({ x: box.x, lines: lines.map(({ paragraph, index, baseline }) => ({ paragraph, index, baseline })) })), overflow, violations })))
                .toStrictEqual(expected.map((frame) => ({ overflow: Option.none(), violations: [], ...frame })));
        }),
    );

    methods.effect.each([
        {
            layout: 'narrows the line whose descent band meets an exclusion and lets later lines run full width',
            exclusion: { x: 0, y: 8.5, width: 20, height: 1 },
            expected: [
                { text: 'AA AA AA', offset: 20, baseline: 8 },
                { text: 'AA AA AA AA', offset: 0, baseline: 18 },
                { text: 'AA', offset: 0, baseline: 28 },
            ],
        },
        {
            layout: 'pushes a line below a full-width exclusion its band meets',
            exclusion: { x: 0, y: 12, width: 55, height: 2 },
            expected: [
                { text: 'AA AA AA AA', offset: 0, baseline: 8 },
                { text: 'AA AA AA AA', offset: 0, baseline: 28 },
            ],
        },
    ])(
        '$layout',
        Effect.fnUntraced(function* ({ exclusion, expected }) {
            const paragraph = yield* paragraphOf({ words: 8, style: ParagraphStyle.make({ keep: KEEP, breaking: { _tag: 'FirstFit' } }) });
            const [frame] = TextFrame.of([paragraph], [setting({ width: 55, height: 100, exclusions: [Region.of(Path.fromShape(Path.Shape.cases.Rect.make(exclusion)))] })]);
            assert.deepStrictEqual(
                frame.columns.flatMap(({ lines }) => lines.map(({ line, baseline }) => ({ text: line.runs.map(({ span }) => span.slice(paragraph.text)).join(''), offset: line.offset, baseline }))),
                expected,
            );
        }),
    );

    methods.effect.each([
        { refused: 'a baseline grid of no increment', accepted: { grid: { increment: 1, start: 0 } }, options: { grid: { increment: 0, start: 0 } } },
        { refused: 'no column', accepted: { columns: 1 }, options: { columns: 0 } },
        { refused: 'a negative gap', accepted: { gap: 0 }, options: { gap: -1 } },
    ])(
        'refuses $refused and takes its nearest valid neighbor',
        Effect.fnUntraced(function* ({ accepted, options }) {
            const paragraphs = [yield* paragraphOf({ words: 1 })] as const;
            assert.strictEqual(TextFrame.of(paragraphs, [setting(accepted)])[0].columns[0].lines.length, 1);
            const refused = Result.try(() => TextFrame.of(paragraphs, [setting(options)]));
            assert.isTrue(Result.isFailure(refused) && Schema.isSchemaError(refused.failure));
        }),
    );

    methods.effect(
        'answers a point with the nearest line and offset, and a span with its boxes, both in the coordinates of the frame box',
        Effect.fnUntraced(function* () {
            const [frame] = TextFrame.of([yield* paragraphOf({ words: 4 })], [setting({ width: 25, y: 100 })]);
            const [first, second] = yield* Effect.fromOption(Option.liftPredicate(frame.columns[0].lines, Predicate.isTupleOfAtLeast(2)));
            assert.deepStrictEqual(Option.getOrThrow(frame.hit(Point.of(-5, second.baseline))), { paragraph: 0, index: 1, offset: second.line.span.start, affinity: 'after' });
            assert.deepStrictEqual(Option.getOrThrow(frame.hit(Point.of(1000, 0))).index, 0);
            assert.deepStrictEqual(
                frame.selection(0, first.line.span).map(({ y, width }) => ({ y, width })),
                [{ y: first.baseline - first.line.ascent, width: first.line.advance() }],
            );
            const ink = Option.getOrThrow(frame.drawing.outline().bounds());
            assert.deepStrictEqual([ink.minY, ink.maxY], [first.baseline - 0.7 * 10, frame.columns[0].lines.at(-1)?.baseline]);
        }),
    );

    methods.effect(
        'starts a frame at the x-height of the weight, width, and optical size it is set in, not at that of the face as opened',
        Effect.fnUntraced(function* () {
            const face = yield* FontLoader.use((loader) => loader.open(readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')))));
            const character = { size: 144, weight: 1000, width: 151 };
            const paragraph = yield* Paragraph.of('nave', { families: [[face]], character });
            const [frame] = TextFrame.of([paragraph], [setting({ width: 2000, height: 400, firstBaseline: 'x-height' })]);
            const xHeight = Option.getOrThrow(face.at(character).height(0x78)) * 144;
            assert.closeTo(frame.columns[0].lines[0]?.baseline ?? 0, xHeight, 0.5);
            assert.isAbove(Math.abs(xHeight - face.aspect('ex-height') * 144), 1);
        }),
    );

    methods.effect(
        'draws the same page from its JSON on the side that receives it',
        Effect.fnUntraced(function* () {
            const face = yield* FontLoader.use((loader) => loader.open(readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')))));
            const paragraph = yield* Paragraph.of(
                ['Set at ', { _tag: 'Text', text: 'weight 700', character: { weight: 700 } }, ' beside ', { _tag: 'Inline', text: 'a square', width: 8, ascent: 8, descent: 0, drawing: new Drawing({ items: [Drawing.Item.Shape({ path: Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 8, height: 8 }) })] }) }],
                { families: [[face]], character: { size: 12 } },
            );
            const [{ drawing }] = TextFrame.of([paragraph], [setting({ width: 90, height: 100 })]);
            const json = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.toEncoded(Drawing.Json)))(drawing.toJSON());
            const received = yield* Schema.decodeEffect(Schema.fromJsonString(Drawing.Json))(json);
            const [sourceBounds, receivedBounds] = [drawing, Drawing.fromJson(received, () => face)].map((page) => Option.getOrThrow(page.outline().bounds()));
            assert.deepStrictEqual(receivedBounds, sourceBounds);
            assert.deepStrictEqual(received.flatMap((item) => (item._tag === 'Glyphs' ? [[item.text, item.font.coordinates['wght']]] : [])).slice(0, 2), [
                ['Set at ', 400],
                ['weight', 700],
            ]);
        }),
    );
});
