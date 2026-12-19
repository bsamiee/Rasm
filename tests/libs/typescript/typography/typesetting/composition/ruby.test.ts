import { it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Line } from '@rasm/typography/composition/line';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Ruby } from '@rasm/typography/composition/ruby';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Array, Effect, Layer, Option, Order, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUBY_FONT = syntheticFont({
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 500, right: 500, top: 700 },
        { name: 'B', unicode: 0x42, advance: 500, right: 500, top: 700 },
        ...[0x6f_22, 0x5b_57, 0x30_4b, 0x30_93, 0x31_0f].map((unicode) => ({ name: `uni${unicode.toString(16).toUpperCase()}`, unicode, advance: 1000, right: 1000, top: 800, bottom: -100 })),
    ],
});
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const RUBY_FACE = Face.open(Face.Source.make({ data: RUBY_FONT }));
const OBJECT = '\u{FFFC}';
const POSITION_ORDER = Order.Struct({ x: Order.Number, y: Order.Number });

// --- [OPERATIONS] ----------------------------------------------------------------------

const paragraph = (font: FontStack, size: number) => (text: string) => Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size }), font })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Ruby', (methods) => {
    methods.effect.each([
        {
            layout: 'alternating levels stacked over, under, then over the base',
            bases: ['A'],
            levels: [{ annotations: ['B'] }, { annotations: ['B'] }, { annotations: ['B'] }],
            expected: {
                width: 10,
                ascent: 36,
                descent: 14,
                runs: [
                    { x: 0, y: 0, advances: [10] },
                    { x: 2.5, y: -12, advances: [5] },
                    { x: 2.5, y: 18, advances: [5] },
                    { x: 2.5, y: 28, advances: [5] },
                ],
            },
        },
        {
            layout: 'a wide annotation overhanging letters on both sides',
            bases: ['A'],
            levels: [{ annotations: ['BBB'], position: 'over' }],
            text: `x${OBJECT}y`,
            object: 1,
            expected: {
                width: 10,
                overhang: { start: 2.5, end: 2.5 },
                runs: [
                    { x: -2.5, y: 18, advances: [5, 5, 5] },
                    { x: 0, y: 0, advances: [10] },
                ],
            },
        },
        {
            layout: 'a wide annotation at the paragraph edges with nothing to overhang',
            bases: ['A'],
            levels: [{ annotations: ['BBB'], position: 'over' }],
            expected: {
                width: 15,
                runs: [
                    { x: 0, y: 18, advances: [5, 5, 5] },
                    { x: 2.5, y: 0, advances: [10] },
                ],
            },
        },
        {
            layout: 'a wide annotation refusing to overhang an adjacent object replacement character',
            bases: ['A'],
            levels: [{ annotations: ['BBB'], position: 'over' }],
            text: `${OBJECT}${OBJECT}y`,
            object: 1,
            expected: {
                width: 12.5,
                overhang: { start: 0, end: 2.5 },
                runs: [
                    { x: 0, y: 18, advances: [5, 5, 5] },
                    { x: 2.5, y: 0, advances: [10] },
                ],
            },
        },
        {
            layout: 'ruby-align start over two ideographs',
            bases: ['漢字'],
            levels: [{ annotations: ['かん'], position: 'over', align: 'start' }],
            expected: {
                width: 40,
                runs: [
                    { x: 0, y: 0, advances: [20, 20] },
                    { x: 0, y: 18, advances: [10, 10] },
                ],
            },
        },
        {
            layout: 'ruby-align center over two ideographs',
            bases: ['漢字'],
            levels: [{ annotations: ['かん'], position: 'over', align: 'center' }],
            expected: {
                width: 40,
                runs: [
                    { x: 0, y: 0, advances: [20, 20] },
                    { x: 10, y: 18, advances: [10, 10] },
                ],
            },
        },
        {
            layout: 'ruby-align space-between over two ideographs',
            bases: ['漢字'],
            levels: [{ annotations: ['かん'], position: 'over', align: 'space-between' }],
            expected: {
                width: 40,
                runs: [
                    { x: 0, y: 0, advances: [20, 20] },
                    { x: 0, y: 18, advances: [30, 10] },
                ],
            },
        },
        {
            layout: 'ruby-align space-around over two ideographs',
            bases: ['漢字'],
            levels: [{ annotations: ['かん'], position: 'over', align: 'space-around' }],
            expected: {
                width: 40,
                runs: [
                    { x: 0, y: 0, advances: [20, 20] },
                    { x: 5, y: 18, advances: [20, 10] },
                ],
            },
        },
        {
            layout: 'group ruby spanning both bases',
            bases: ['A', 'AA'],
            levels: [{ annotations: ['B'], position: 'over' }],
            expected: {
                width: 30,
                runs: [
                    { x: 0, y: 0, advances: [10] },
                    { x: 10, y: 0, advances: [10, 10] },
                    { x: 12.5, y: 18, advances: [5] },
                ],
            },
        },
        {
            layout: 'mono ruby pairing each annotation with its base left to right',
            bases: ['A', 'AA'],
            levels: [{ annotations: ['B', 'BB'], position: 'over' }],
            expected: {
                width: 30,
                runs: [
                    { x: 0, y: 0, advances: [10] },
                    { x: 2.5, y: 18, advances: [5] },
                    { x: 10, y: 0, advances: [10, 10] },
                    { x: 15, y: 18, advances: [5, 5] },
                ],
            },
        },
        {
            layout: 'mono ruby pairing each annotation with its base right to left',
            bases: ['A', 'AA'],
            levels: [{ annotations: ['B', 'BB'], position: 'over' }],
            direction: 'RTL',
            expected: {
                width: 30,
                runs: [
                    { x: 0, y: 0, advances: [10, 10] },
                    { x: 5, y: 18, advances: [5, 5] },
                    { x: 20, y: 0, advances: [10] },
                    { x: 22.5, y: 18, advances: [5] },
                ],
            },
        },
        {
            layout: 'inter-character ruby set upright to the right of its base',
            bases: ['漢'],
            levels: [{ annotations: ['ㄏ'], position: 'inter-character' }],
            expected: {
                width: 30,
                ascent: 16,
                runs: [
                    { x: 0, y: 0, advances: [20] },
                    { x: 25, y: 11, advances: [0] },
                ],
            },
        },
    ] as const)(
        'lays out $layout',
        Effect.fnUntraced(function* ({ bases, levels, text = OBJECT, object = 0, direction = 'LTR' as const, expected }, testContext) {
            const font = FontStack.of([yield* RUBY_FACE]);
            const [primary, ruby] = yield* Effect.all([Effect.forEach(bases, paragraph(font, 20)), Effect.forEach(levels, (level) => Effect.map(Effect.forEach(level.annotations, paragraph(font, 10)), (annotations) => ({ ...level, annotations })))]);
            const { width, ascent, descent, overhang, runs } = Ruby.of(primary, ruby).inline(BidiInfo.of(text, Option.some(direction)), object);

            testContext
                .expect({
                    width,
                    ascent,
                    descent,
                    overhang,
                    runs: Array.sort(
                        runs.map(({ run, x, y }) => ({ x, y, advances: Line.Run.match(run, { Shaped: ({ shaped }) => shaped.glyphs.map(Struct.get('xAdvance')), Inline: () => [] }) })),
                        POSITION_ORDER,
                    ),
                })
                .toStrictEqual({ ascent: 26, descent: 4, overhang: { start: 0, end: 0 }, ...expected });
        }),
    );
});
