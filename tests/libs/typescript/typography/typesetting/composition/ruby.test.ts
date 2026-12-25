import { it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { Line } from '@rasm/typesetting/composition/line';
import { Drawing } from '@rasm/typesetting/drawing';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { Array, Effect, Order } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const RUBY_FONT = sampleFont({
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 500, right: 500, top: 700 },
        { name: 'B', unicode: 0x42, advance: 500, right: 500, top: 700 },
        ...[0x6f_22, 0x5b_57, 0x30_4b, 0x30_93, 0x31_0f].map((unicode) => ({ name: `uni${unicode.toString(16).toUpperCase()}`, unicode, advance: 1000, right: 1000, top: 800, bottom: -100 })),
    ],
});
const RUBY_FACE = FontLoader.use((loader) => loader.open(RUBY_FONT));
const RUN_ORDER = Order.mapInput(Order.Struct({ x: Order.Number, y: Order.Number }), ({ xs, y }: { readonly xs: readonly number[]; readonly y: number }) => ({ x: xs[0] ?? 0, y }));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('Ruby', (methods) => {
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
                    { y: 0, xs: [0] },
                    { y: -12, xs: [2.5] },
                    { y: 18, xs: [2.5] },
                    { y: 28, xs: [2.5] },
                ],
            },
        },
        {
            layout: 'a wide annotation overhanging letters on both sides',
            bases: ['A'],
            levels: [{ annotations: ['BBB'], position: 'over' }],
            before: 'x',
            after: 'y',
            expected: {
                width: 10,
                overhang: { start: 2.5, end: 2.5 },
                runs: [
                    { y: 18, xs: [-2.5, 2.5, 7.5] },
                    { y: 0, xs: [0] },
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
                    { y: 18, xs: [0, 5, 10] },
                    { y: 0, xs: [2.5] },
                ],
            },
        },
        {
            layout: 'a wide annotation refusing to overhang an adjacent object replacement character',
            bases: ['A'],
            levels: [{ annotations: ['BBB'], position: 'over' }],
            before: { _tag: 'Inline', width: 0, ascent: 0, descent: 0 },
            after: 'y',
            expected: {
                width: 12.5,
                overhang: { start: 0, end: 2.5 },
                runs: [
                    { y: 18, xs: [0, 5, 10] },
                    { y: 0, xs: [2.5] },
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
                    { y: 0, xs: [0, 20] },
                    { y: 18, xs: [0, 10] },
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
                    { y: 0, xs: [0, 20] },
                    { y: 18, xs: [10, 20] },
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
                    { y: 0, xs: [0, 20] },
                    { y: 18, xs: [0, 30] },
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
                    { y: 0, xs: [0, 20] },
                    { y: 18, xs: [5, 25] },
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
                    { y: 0, xs: [0] },
                    { y: 0, xs: [10, 20] },
                    { y: 18, xs: [12.5] },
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
                    { y: 0, xs: [0] },
                    { y: 18, xs: [2.5] },
                    { y: 0, xs: [10, 20] },
                    { y: 18, xs: [15, 20] },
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
                    { y: 0, xs: [0, 10] },
                    { y: 18, xs: [5, 10] },
                    { y: 0, xs: [20] },
                    { y: 18, xs: [22.5] },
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
                    { y: 0, xs: [0] },
                    { y: 2.5, xs: [20] },
                ],
            },
        },
    ] as const)(
        'lays out $layout',
        Effect.fnUntraced(function* ({ bases, levels, before = '', after = '', direction = 'LTR' as const, expected }, testContext) {
            const paragraph = yield* Paragraph.of([before, { _tag: 'Ruby', bases, levels }, after], { families: [[yield* RUBY_FACE]], character: { size: 20 }, paragraph: { direction } });
            const boxes = paragraph.compose()[0].runs.flatMap(Line.Run.$match({ Shaped: () => [], Inline: ({ box: { drawing, ...box } }) => (drawing === undefined ? [] : [{ ...box, drawing }]) }));
            testContext
                .expect(
                    boxes.map(({ width, ascent, descent, overhang, drawing }) => ({
                        width,
                        ascent,
                        descent,
                        overhang,
                        runs: Array.sort(
                            drawing.items.filter(Drawing.Item.$is('Glyphs')).map(({ glyphs }) => ({ y: glyphs[0]?.y ?? 0, xs: glyphs.map(({ x }) => x) })),
                            RUN_ORDER,
                        ),
                    })),
                )
                .toStrictEqual([{ ascent: 26, descent: 4, overhang: { start: 0, end: 0 }, ...expected }]);
        }),
    );
});
