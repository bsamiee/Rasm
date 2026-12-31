import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, Effect, Number } from 'effect';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { ScatterCases } from '#/scatter.cases';

// --- [VALUES] --------------------------------------------------------------------------

const schemes = ['light', 'dark'] as const;

// --- [FIXTURES] ------------------------------------------------------------------------

const drawnAsSvg = Effect.gen(function* () {
    const { marks, surface } = yield* drawChart(ScatterCases.few);
    const spots = marks()
        .slice(1)
        .map(({ x, y }) => ({ x, y }));
    const shades = Effect.map(pixelsOf(surface), ({ at }) => spots.map(({ x, y }) => ({ x, y, shade: at(x, y) })));
    return yield* Effect.forEach(schemes, (colorScheme) =>
        Effect.gen(function* () {
            yield* emulateMedia({ colorScheme });
            return { colorScheme, marks: yield* shades };
        }),
    );
}).pipe(Effect.scoped);

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'paints marks over the element budget as SVG shows them, and again once the page turns dark',
    Effect.fnUntraced(function* () {
        const expected = yield* drawnAsSvg;
        const { act, container, marks, surface } = yield* drawChart(ScatterCases.fewOnCanvas);
        yield* act(() => vi.waitFor(() => assert.isNotNull(container.querySelector('canvas'))));
        assert.lengthOf(marks(), 0);
        assert.lengthOf(new Set(expected.map(({ marks: spots }) => spots.map(({ shade }) => shade).join(' '))), schemes.length);
        yield* Effect.forEach(
            expected,
            Effect.fnUntraced(function* ({ colorScheme, marks: spots }) {
                yield* emulateMedia({ colorScheme });
                const farthest = yield* Effect.map(pixelsOf(surface), ({ at }) => Number.ReducerMax.combineAll(spots.flatMap(({ x, y, shade }) => Array.zipWith(at(x, y), shade, (channel, reference) => Math.abs(channel - reference))))).pipe(Effect.repeat({ until: (distance) => distance <= 12, times: 20 }));
                assert.isAtMost(farthest, 12, colorScheme);
            }),
        );
    }),
);

it.live(
    'draws marks over the element budget as SVG where a browser gives no canvas',
    Effect.fnUntraced(function* () {
        yield* Effect.acquireRelease(
            Effect.sync(() => vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null)),
            (refused) => Effect.sync(() => refused.mockRestore()),
        );
        const { act, marks } = yield* drawChart(ScatterCases.fewOnCanvas);

        yield* act(() => vi.waitFor(() => assert.lengthOf(marks(), 12)));
    }),
);
