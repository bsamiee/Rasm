import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, Effect, Number } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { BarsCases } from '#/bars.cases';
import { CandlesCases } from '#/candles.cases';
import { bars } from '#/fixtures/bars.browser';
import { drawChart } from '#/fixtures/drawn-chart.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const isAlike = (one: readonly number[], other: readonly number[]) => Array.zip(one, other).every(([channel, reference]) => Math.abs(channel - reference) < 12);

const paintedAt = ({ at, height }: Effect.Success<ReturnType<typeof pixelsOf>>, x: number, y: number) => {
    const column = Array.makeBy(height, (row) => at(Math.round(x), row));
    const color = at(Math.round(x), Math.round(y));
    const top = column.findLastIndex((pixel, row) => row <= y && !isAlike(pixel, color)) + 1;
    const bottom = column.findIndex((pixel, row) => row >= y && !isAlike(pixel, color));
    return { top, bottom: bottom === -1 ? height : bottom };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'stands every bar of a logarithmic axis on one foot, each as long as its logarithm',
    Effect.fnUntraced(function* () {
        const { marks } = yield* drawChart(BarsCases.logarithmic);
        const lengths = marks().map(({ top, bottom }) => bottom - top);
        const unit = (lengths[0] ?? 0) / Math.log10(3);

        assert.isAbove(unit, 10);
        assert.strictEqual(new Set(marks().map(({ bottom }) => Math.round(bottom))).size, 1);
        Array.zip(lengths, [3, 40, 900, 12_000]).forEach(([length, value]) => assert.approximately(length, Math.log10(value) * unit, 1));
    }),
);

it.effect(
    'keeps bars of a date axis as wide as a day allows when two rows are a millisecond apart',
    Effect.fnUntraced(function* () {
        const widthsOf = ({ marks }: { readonly marks: () => readonly { readonly tag: string; readonly width: number }[] }) =>
            marks()
                .filter(({ tag }) => tag === 'rect')
                .map(({ width }) => width);
        const [expected = 0] = yield* Effect.map(drawChart(CandlesCases.autumn), widthsOf);
        const corrected = yield* Effect.map(drawChart(CandlesCases.corrected), widthsOf);

        assert.isAbove(expected, 5);
        corrected.forEach((width) => assert.approximately(width, expected, 0.5));
    }),
);

it.effect(
    'paints bars between the ends of a stated range alone',
    Effect.fnUntraced(function* () {
        const { marks, surface, ticks, valueAt } = yield* drawChart(BarsCases.cut);
        const pixels = yield* pixelsOf(surface);
        const labels = ticks('y').map(({ y }) => y);
        const ceiling = Number.ReducerMin.combineAll(labels);
        const floor = Number.ReducerMax.combineAll(labels);
        const painted = marks().map(({ x, top }) => paintedAt(pixels, x, Math.max(top, ceiling) + 20));

        assert.lengthOf(marks(), 3);
        painted.forEach(({ bottom }) => assert.approximately(bottom, floor, 3));
        assert.approximately(valueAt('y', painted[0]?.top ?? 0), 80, 1);
        assert.approximately(painted[2]?.top ?? 0, ceiling, 2);
    }),
);

it.effect.each([
    { stack: 'an upright', isUpright: true, drawn: drawChart(BarsCases.thin), at: (depth: number, inward: number) => ({ down: depth, right: inward }) },
    { stack: 'a lying', isUpright: false, drawn: drawChart(BarsCases.lying), at: (depth: number, inward: number) => ({ down: inward, right: -depth }) },
])(
    'rounds both ends of $stack stack as one shape, however thin its last part is',
    Effect.fnUntraced(function* ({ drawn, at, isUpright }) {
        const { marks, surface } = yield* drawn;
        const pixels = yield* pixelsOf(surface);
        const stacks = Array.chunksOf(marks(), 2).map((parts) => ({
            left: Number.ReducerMin.combineAll(parts.map(({ left }) => left)),
            right: Number.ReducerMax.combineAll(parts.map(({ right }) => right)),
            top: Number.ReducerMin.combineAll(parts.map(({ top }) => top)),
            bottom: Number.ReducerMax.combineAll(parts.map(({ bottom }) => bottom)),
        }));

        assert.lengthOf(stacks, 2);
        stacks.forEach(({ left, right, top, bottom }, index) => {
            const sign = index === 0 ? 1 : -1;
            const probe = (depth: number, inward: number) => {
                const { down, right: across } = at(depth * sign, inward);
                const corner = isUpright ? { x: left, y: sign === 1 ? top : bottom } : { x: sign === 1 ? right : left, y: top };
                return pixels.at(Math.round(corner.x + across), Math.round(corner.y + down));
            };
            const ground = probe(-3, 8);
            assert.isTrue(isAlike(probe(5, 1), ground), 'the curve runs on through the part below');
            assert.isFalse(isAlike(probe(5, 8), ground), 'the part below is painted');
            assert.isFalse(isAlike(probe(24, 1), ground), 'the side is straight past the curve');
        });
    }),
);

it.effect(
    'leads a bar from value to value without a jump, also when the next value comes on its way',
    Effect.fnUntraced(function* () {
        const { act, container, hold, marks, surface, valueAt } = yield* drawChart(BarsCases.single);
        const [{ x, bottom } = { x: 0, bottom: 0 }] = marks();
        const moves = animationsOf(container);
        const read = Effect.map(pixelsOf(surface), (pixels) => valueAt('y', paintedAt(pixels, x, bottom - 4).top));
        const supply = (values: Readonly<Record<string, readonly number[]>>) => hold(bars(values, { limits: [0, 100] }));
        assert.approximately(yield* read, 20, 1);
        yield* supply({ Bern: [80], Kyoto: [100] });
        yield* moves.seek({ progress: 0 });
        assert.approximately(yield* read, 20, 1);
        yield* moves.seek({ progress: 0.3 });
        const halfway = yield* read;
        assert.isTrue(halfway > 22 && halfway < 80, `${halfway} lies between 20 and 80`);
        yield* supply({ Bern: [40], Kyoto: [100] });
        yield* moves.seek({ progress: 0 });
        assert.approximately(yield* read, halfway, 1);
        yield* moves.finish;
        yield* act(() => vi.waitFor(() => assert.isNull(container.querySelector('[data-moving]'))));

        assert.approximately(valueAt('y', marks()[0]?.top ?? 0), 40, 0.5);
    }),
);

it.effect(
    'grows a new bar from its foot and takes a gone one back to it',
    Effect.fnUntraced(function* () {
        const { act, container, hold, marks, surface } = yield* drawChart(BarsCases.single);
        const foot = marks()[0]?.bottom ?? 0;
        yield* hold(bars({ Kyoto: [100], Lagos: [100] }, { limits: [0, 100] }));
        assert.lengthOf(container.querySelectorAll('[data-moving]'), 3);
        yield* animationsOf(container).seek({ progress: 0.4 });
        const pixels = yield* pixelsOf(surface);
        const painted = Array.makeBy(Math.floor(pixels.width / 4), (index) => index * 4).filter((x) => !isAlike(pixels.at(x, Math.round(foot) - 6), pixels.at(1, 1)));
        const columns = painted
            .filter((x) => painted.includes(x - 16) && painted.includes(x + 16))
            .map((x) => paintedAt(pixels, x, foot - 6))
            .filter(({ top }) => foot - top < foot / 2);

        assert.isNotEmpty(columns);
        columns.forEach(({ bottom }) => assert.approximately(bottom, foot, 3));
        yield* animationsOf(container).finish;
        yield* act(() => vi.waitFor(() => assert.lengthOf(marks(), 2)));
    }),
);

it.effect(
    'switches a series off and on, and leaves the others, their colors and the axis where they are',
    Effect.fnUntraced(function* () {
        const { act, container, marks, ticks, tooltips, point } = yield* drawChart(BarsCases.stacked);
        const settle = Effect.andThen(
            animationsOf(container).finish,
            act(() => vi.waitFor(() => assert.isNull(container.querySelector('[data-moving]')))),
        );
        const entry = page.getByRole('button', { name: '2025' });
        const others = () => marks().filter(({ series }) => series !== '2025');
        const before = { marks: marks(), others: others(), axis: ticks('y') };
        yield* act(() => entry.click());
        yield* settle;
        yield* point(before.others[0]?.x ?? 0, before.others[0]?.y ?? 0);

        assert.deepStrictEqual({ others: marks(), axis: ticks('y') }, { others: before.others, axis: before.axis });
        assert.strictEqual(entry.element().getAttribute('aria-pressed'), 'false');
        assert.notInclude(tooltips()[0], '2025');
        yield* act(() => entry.click());
        yield* settle;
        yield* act(() => userEvent.hover(container.querySelector('figcaption') ?? container));

        assert.deepStrictEqual(marks(), before.marks);
    }),
);
