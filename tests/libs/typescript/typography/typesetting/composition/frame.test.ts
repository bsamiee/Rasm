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

const LATIN_FONT = syntheticFont({
    glyphs: [
        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
        { name: 'A', unicode: 0x41, advance: 500, right: 500, top: 700 },
    ],
});
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const LATIN_FACE = Face.open(Face.Source.make({ data: LATIN_FONT }));
const FREE_KEEP = { next: 0, lines: { _tag: 'Free' }, start: 'anywhere' } as const;
const FREE = ParagraphStyle.make({ keep: FREE_KEEP });

// --- [OPERATIONS] ----------------------------------------------------------------------

const paragraphOf = ({ text, style }: { readonly text: string; readonly style: ParagraphStyle }) => Effect.flatMap(LATIN_FACE, (face) => Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 10 }), font: FontStack.of([face]) })]));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Frame', (methods) => {
    methods.effect.each([
        {
            layout: 'threads overflow from a full frame into the next frame of the thread',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 100, width: 30, height: 30 }), gap: 0 }), Frame.Setting.make({ box: Box.make({ x: 0, y: 200, width: 30, height: 30 }), gap: 0 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 108 },
                                { paragraph: 0, index: 1, baseline: 118 },
                                { paragraph: 0, index: 2, baseline: 128 },
                            ],
                        },
                    ],
                    overflow: Option.some({ paragraph: 0, line: 3 }),
                    verdicts: [],
                },
                { columns: [{ x: 0, lines: [{ paragraph: 0, index: 3, baseline: 208 }] }], overflow: Option.none(), verdicts: [] },
            ],
        },
        {
            layout: 'fills columns left to right in a left-to-right paragraph',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                                { paragraph: 0, index: 2, baseline: 28 },
                            ],
                        },
                        { x: 40, lines: [{ paragraph: 0, index: 3, baseline: 8 }] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'fills columns right to left in a right-to-left paragraph',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: ParagraphStyle.make({ direction: Option.some('RTL'), keep: FREE_KEEP }) }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        {
                            x: 40,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                                { paragraph: 0, index: 2, baseline: 28 },
                            ],
                        },
                        { x: 0, lines: [{ paragraph: 0, index: 3, baseline: 8 }] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'leaves the last column empty when an unbalanced frame holds every line in the first',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 100 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                                { paragraph: 0, index: 2, baseline: 28 },
                                { paragraph: 0, index: 3, baseline: 38 },
                            ],
                        },
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'splits lines evenly across balanced columns',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 100 }), columns: 2, gap: 10, balance: true })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                            ],
                        },
                        {
                            x: 40,
                            lines: [
                                { paragraph: 0, index: 2, baseline: 8 },
                                { paragraph: 0, index: 3, baseline: 18 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'moves a line to the next column to keep two widow lines together',
            paragraphs: [{ text: 'AA AA AA AA AA AA AA AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, lines: { _tag: 'Ends', start: 1, end: 2 } } }) }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                            ],
                        },
                        {
                            x: 40,
                            lines: [
                                { paragraph: 0, index: 2, baseline: 8 },
                                { paragraph: 0, index: 3, baseline: 18 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [{ paragraph: 0, line: 2, reason: { _tag: 'Widow' }, moved: true }],
                },
            ],
        },
        {
            layout: 'moves a paragraph start to the next column to avoid an orphan line',
            paragraphs: [
                { text: 'AA AA AA AA', style: FREE },
                { text: 'AA AA AA AA AA AA AA AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, lines: { _tag: 'Ends', start: 2, end: 1 } } }) },
            ],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                            ],
                        },
                        {
                            x: 40,
                            lines: [
                                { paragraph: 1, index: 0, baseline: 8 },
                                { paragraph: 1, index: 1, baseline: 18 },
                                { paragraph: 1, index: 2, baseline: 28 },
                            ],
                        },
                    ],
                    overflow: Option.some({ paragraph: 1, line: 3 }),
                    verdicts: [{ paragraph: 1, line: 0, reason: { _tag: 'Orphan' }, moved: true }],
                },
            ],
        },
        {
            layout: 'snaps every line of a grid-aligned paragraph to the baseline grid',
            paragraphs: [{ text: 'AA AA AA AA AA AA', style: ParagraphStyle.make({ keep: FREE_KEEP, grid: 'all' }) }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, grid: Option.some({ increment: 12, start: 10 }) })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 10 },
                                { paragraph: 0, index: 1, baseline: 22 },
                                { paragraph: 0, index: 2, baseline: 34 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'snaps only the first line of a first-line grid paragraph to the baseline grid',
            paragraphs: [{ text: 'AA AA AA AA AA AA', style: ParagraphStyle.make({ keep: FREE_KEEP, grid: 'first' }) }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, grid: Option.some({ increment: 12, start: 10 }) })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 10 },
                                { paragraph: 0, index: 1, baseline: 20 },
                                { paragraph: 0, index: 2, baseline: 30 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'ignores the baseline grid for a paragraph outside the grid',
            paragraphs: [{ text: 'AA AA AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, grid: Option.some({ increment: 12, start: 10 }) })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                                { paragraph: 0, index: 2, baseline: 28 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'sets the first baseline at the font ascent',
            paragraphs: [{ text: 'AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 8 },
                                { paragraph: 0, index: 1, baseline: 18 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'sets the first baseline one line height down',
            paragraphs: [{ text: 'AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, firstBaseline: { _tag: 'Leading' } })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 10 },
                                { paragraph: 0, index: 1, baseline: 20 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'sets the first baseline at a fixed offset',
            paragraphs: [{ text: 'AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, firstBaseline: { _tag: 'Fixed', offset: 24 } })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 24 },
                                { paragraph: 0, index: 1, baseline: 34 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'lowers the first baseline to the frame minimum above the font ascent',
            paragraphs: [{ text: 'AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, minimum: 15 })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 15 },
                                { paragraph: 0, index: 1, baseline: 25 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'aligns the last baseline to the frame bottom',
            paragraphs: [{ text: 'AA AA AA AA', style: FREE }],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 30, height: 40 }), gap: 0, vertical: { _tag: 'Bottom' } })],
            expected: [
                {
                    columns: [
                        {
                            x: 0,
                            lines: [
                                { paragraph: 0, index: 0, baseline: 30 },
                                { paragraph: 0, index: 1, baseline: 40 },
                            ],
                        },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'lets a paragraph starting anywhere follow the previous one in its column',
            paragraphs: [
                { text: 'AA', style: FREE },
                { text: 'AA', style: FREE },
            ],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 }), Frame.Setting.make({ box: Box.make({ x: 0, y: 100, width: 70, height: 30 }), columns: 2, gap: 10 })],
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
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
                {
                    columns: [
                        { x: 0, lines: [] },
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'starts a column-start paragraph in the next column',
            paragraphs: [
                { text: 'AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, start: 'column' } }) },
                { text: 'AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, start: 'column' } }) },
            ],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 }), Frame.Setting.make({ box: Box.make({ x: 0, y: 100, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        { x: 0, lines: [{ paragraph: 0, index: 0, baseline: 8 }] },
                        { x: 40, lines: [{ paragraph: 1, index: 0, baseline: 8 }] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
                {
                    columns: [
                        { x: 0, lines: [] },
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
        {
            layout: 'starts a frame-start paragraph in the next frame',
            paragraphs: [
                { text: 'AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, start: 'frame' } }) },
                { text: 'AA', style: ParagraphStyle.make({ keep: { ...FREE_KEEP, start: 'frame' } }) },
            ],
            thread: [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 70, height: 30 }), columns: 2, gap: 10 }), Frame.Setting.make({ box: Box.make({ x: 0, y: 100, width: 70, height: 30 }), columns: 2, gap: 10 })],
            expected: [
                {
                    columns: [
                        { x: 0, lines: [{ paragraph: 0, index: 0, baseline: 8 }] },
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.some({ paragraph: 1, line: 0 }),
                    verdicts: [],
                },
                {
                    columns: [
                        { x: 0, lines: [{ paragraph: 1, index: 0, baseline: 108 }] },
                        { x: 40, lines: [] },
                    ],
                    overflow: Option.none(),
                    verdicts: [],
                },
            ],
        },
    ] as const)(
        '$layout',
        Effect.fnUntraced(function* ({ paragraphs, thread, expected }, testContext) {
            const frames = Frame.of(yield* Effect.all(Array.map(paragraphs, paragraphOf)), thread);

            testContext.expect(frames.map(({ columns, overflow, verdicts }) => ({ columns: columns.map(({ box, lines }) => ({ x: box.x, lines: lines.map(({ paragraph, index, baseline }) => ({ paragraph, index, baseline })) })), overflow, verdicts }))).toStrictEqual(expected);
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
            const text = 'AA AA AA AA AA AA AA AA';
            const [frame] = Frame.of([yield* paragraphOf({ text, style: ParagraphStyle.make({ keep: FREE_KEEP, breaking: { _tag: 'FirstFit' } }) })], [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 55, height: 100 }), gap: 0, exclusions: [Region.of(Path.fromShape(Path.Shape.cases.Rect.make(exclusion)))] })]);

            assert.deepStrictEqual(
                frame.columns.flatMap(({ lines }) => lines.map(({ line, baseline }) => ({ text: line.runs.map(({ span }) => span.slice(text)).join(''), offset: line.offset, baseline }))),
                expected,
            );
        }),
    );
});
