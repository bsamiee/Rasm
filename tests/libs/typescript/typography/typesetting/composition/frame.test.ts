import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Frame } from '@rasm/typography/composition/frame';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const LATIN_FACE = Face.open(
    Face.Source.make({
        data: syntheticFont({
            glyphs: [
                { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                { name: 'A', unicode: 0x41, advance: 500, right: 500, top: 700 },
            ],
        }),
    }),
);
const KEEP = ParagraphStyle.fields.keep.schema.make({ lines: ParagraphStyle.fields.keep.schema.fields.lines.schema.cases.Free.make({}) });
const FREE = ParagraphStyle.make({ keep: KEEP });

// --- [OPERATIONS] ----------------------------------------------------------------------

const paragraphOf = ({ words, style = FREE }: { readonly words: number; readonly style?: ParagraphStyle }) => {
    const text = Array.replicate('AA', words).join(' ');
    return Effect.flatMap(LATIN_FACE, (face) => Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 10 }), font: FontStack.of([face]) })]));
};

const setting = ({ width = 30, height = 30, y = 0, gap = 0, ...options }: Partial<Pick<Box, 'width' | 'height' | 'y'>> & Omit<Parameters<typeof Frame.Setting.make>[0], 'box' | 'gap'> & { readonly gap?: number } = {}) => Frame.Setting.make({ box: Box.make({ x: 0, y, width, height }), gap, ...options });

const column = (x: number, baselines: readonly number[], { paragraph = 0, index = 0 }: Partial<Pick<Frame['columns'][number]['lines'][number], 'paragraph' | 'index'>> = {}) => ({ x, lines: baselines.map((baseline, offset) => ({ paragraph, index: index + offset, baseline })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Frame', (methods) => {
    const twoColumns = setting({ width: 70, columns: 2, gap: 10 });
    const grid = setting({ height: 40, grid: Option.some({ increment: 12, start: 10 }) });
    const starts = [twoColumns, setting({ y: 100, width: 70, columns: 2, gap: 10 })] as const;
    methods.effect.each([
        {
            layout: 'threads overflow from a full frame into the next frame of the thread',
            paragraphs: [{ words: 8 }],
            thread: [setting({ y: 100 }), setting({ y: 200 })],
            expected: [{ columns: [column(0, [108, 118, 128])], overflow: Option.some({ paragraph: 0, line: 3 }) }, { columns: [column(0, [208], { index: 3 })] }],
        },
        { layout: 'fills columns left to right in a left-to-right paragraph', paragraphs: [{ words: 8 }], thread: [twoColumns], expected: [{ columns: [column(0, [8, 18, 28]), column(40, [8], { index: 3 })] }] },
        { layout: 'fills columns right to left in a right-to-left paragraph', paragraphs: [{ words: 8, style: ParagraphStyle.make({ direction: Option.some('RTL'), keep: KEEP }) }], thread: [twoColumns], expected: [{ columns: [column(40, [8, 18, 28]), column(0, [8], { index: 3 })] }] },
        { layout: 'leaves the last column empty when an unbalanced frame holds every line in the first', paragraphs: [{ words: 8 }], thread: [setting({ width: 70, height: 100, columns: 2, gap: 10 })], expected: [{ columns: [column(0, [8, 18, 28, 38]), column(40, [])] }] },
        { layout: 'splits lines evenly across balanced columns', paragraphs: [{ words: 8 }], thread: [setting({ width: 70, height: 100, columns: 2, gap: 10, balance: true })], expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18], { index: 2 })] }] },
        {
            layout: 'moves a line to the next column to keep two widow lines together',
            paragraphs: [{ words: 8, style: ParagraphStyle.make({ keep: { ...KEEP, lines: { _tag: 'Ends', start: 1, end: 2 } } }) }],
            thread: [twoColumns],
            expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18], { index: 2 })], verdicts: [{ paragraph: 0, line: 2, reason: { _tag: 'Widow' }, moved: true }] }],
        },
        {
            layout: 'moves a paragraph start to the next column to avoid an orphan line',
            paragraphs: [{ words: 4 }, { words: 8, style: ParagraphStyle.make({ keep: { ...KEEP, lines: { _tag: 'Ends', start: 2, end: 1 } } }) }],
            thread: [twoColumns],
            expected: [{ columns: [column(0, [8, 18]), column(40, [8, 18, 28], { paragraph: 1 })], overflow: Option.some({ paragraph: 1, line: 3 }), verdicts: [{ paragraph: 1, line: 0, reason: { _tag: 'Orphan' }, moved: true }] }],
        },
        { layout: 'snaps every line of a grid-aligned paragraph to the baseline grid', paragraphs: [{ words: 6, style: ParagraphStyle.make({ keep: KEEP, grid: 'all' }) }], thread: [grid], expected: [{ columns: [column(0, [10, 22, 34])] }] },
        { layout: 'snaps only the first line of a first-line grid paragraph to the baseline grid', paragraphs: [{ words: 6, style: ParagraphStyle.make({ keep: KEEP, grid: 'first' }) }], thread: [grid], expected: [{ columns: [column(0, [10, 20, 30])] }] },
        { layout: 'ignores the baseline grid for a paragraph outside the grid', paragraphs: [{ words: 6 }], thread: [grid], expected: [{ columns: [column(0, [8, 18, 28])] }] },
        { layout: 'sets the first baseline at the font ascent', paragraphs: [{ words: 4 }], thread: [setting({ height: 40 })], expected: [{ columns: [column(0, [8, 18])] }] },
        { layout: 'sets the first baseline one line height down', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, firstBaseline: { _tag: 'Leading' } })], expected: [{ columns: [column(0, [10, 20])] }] },
        { layout: 'sets the first baseline at a fixed offset', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, firstBaseline: { _tag: 'Fixed', offset: 24 } })], expected: [{ columns: [column(0, [24, 34])] }] },
        { layout: 'lowers the first baseline to the frame minimum above the font ascent', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, minimum: 15 })], expected: [{ columns: [column(0, [15, 25])] }] },
        { layout: 'aligns the last baseline to the frame bottom', paragraphs: [{ words: 4 }], thread: [setting({ height: 40, vertical: { _tag: 'Bottom' } })], expected: [{ columns: [column(0, [30, 40])] }] },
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
            expected: [{ columns: [column(0, [8]), column(40, [])], overflow: Option.some({ paragraph: 1, line: 0 }) }, { columns: [column(0, [108], { paragraph: 1 }), column(40, [])] }],
        },
    ] as const)(
        '$layout',
        Effect.fnUntraced(function* ({ paragraphs, thread, expected }, testContext) {
            const frames = Frame.of(yield* Effect.all(Array.map(paragraphs, paragraphOf)), thread);
            testContext
                .expect(frames.map(({ columns, overflow, verdicts }) => ({ columns: columns.map(({ box, lines }) => ({ x: box.x, lines: lines.map(({ paragraph, index, baseline }) => ({ paragraph, index, baseline })) })), overflow, verdicts })))
                .toStrictEqual(expected.map((frame) => ({ overflow: Option.none(), verdicts: [], ...frame })));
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
            const [frame] = Frame.of([paragraph], [setting({ width: 55, height: 100, exclusions: [Region.of(Path.fromShape(Path.Shape.cases.Rect.make(exclusion)))] })]);
            assert.deepStrictEqual(
                frame.columns.flatMap(({ lines }) => lines.map(({ line, baseline }) => ({ text: line.runs.map(({ span }) => span.slice(paragraph.text)).join(''), offset: line.offset, baseline }))),
                expected,
            );
        }),
    );
});
