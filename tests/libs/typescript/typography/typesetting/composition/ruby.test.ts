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
const LTR_OBJECT = BidiInfo.of('\u{FFFC}', Option.some('LTR'));
const POSITION_ORDER = Order.Struct({ x: Order.Number, y: Order.Number });

// --- [OPERATIONS] ----------------------------------------------------------------------

const paragraph = (size: number) => (text: string) => Effect.flatMap(RUBY_FACE, (face) => Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size }), font: FontStack.of([face]) })]));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Ruby', (methods) => {
    methods.effect.each([
        {
            layout: 'alternating levels stacked over, under, then over the base',
            bases: ['A'],
            levels: [{ annotations: ['B'] }, { annotations: ['B'] }, { annotations: ['B'] }],
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 10,
                ascent: 36,
                descent: 14,
                overhang: { start: 0, end: 0 },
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
            context: BidiInfo.of('x\u{FFFC}y', Option.some('LTR')),
            at: 1,
            expected: {
                width: 10,
                ascent: 26,
                descent: 4,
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 15,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: BidiInfo.of('\u{FFFC}\u{FFFC}y', Option.some('LTR')),
            at: 1,
            expected: {
                width: 12.5,
                ascent: 26,
                descent: 4,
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 40,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 40,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 40,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 40,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 30,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 30,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: BidiInfo.of('\u{FFFC}', Option.some('RTL')),
            at: 0,
            expected: {
                width: 30,
                ascent: 26,
                descent: 4,
                overhang: { start: 0, end: 0 },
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
            context: LTR_OBJECT,
            at: 0,
            expected: {
                width: 30,
                ascent: 16,
                descent: 4,
                overhang: { start: 0, end: 0 },
                runs: [
                    { x: 0, y: 0, advances: [20] },
                    { x: 25, y: 11, advances: [0] },
                ],
            },
        },
    ] as const)(
        'lays out $layout',
        Effect.fnUntraced(function* ({ bases, levels, context, at, expected }, testContext) {
            const ruby = Ruby.of(yield* Effect.all(Array.map(bases, paragraph(20))), yield* Effect.all(Array.map(levels, (level) => Effect.map(Effect.all(Array.map(level.annotations, paragraph(10))), (annotations) => ({ ...level, annotations })))));
            const { width, ascent, descent, overhang, runs } = ruby.inline(context, at);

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
                .toStrictEqual(expected);
        }),
    );
});
