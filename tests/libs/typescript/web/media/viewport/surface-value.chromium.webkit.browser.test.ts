import '@rasm/web-media/viewport/scene-viewport.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { SceneViewportCases } from '#/viewport/scene-viewport.cases';

// --- [VALUES] --------------------------------------------------------------------------

const HALF_VIEW = Math.PI / 12;
const SIDE = 400;
const FOCAL = SIDE / 2 / Math.tan(HALF_VIEW);

// --- [FIXTURES] ------------------------------------------------------------------------

const drawn = Effect.fnUntraced(function* (state: Exclude<keyof typeof SceneViewportCases, 'failing'>) {
    const { container } = yield* openCase(SceneViewportCases[state], { width: SIDE, height: SIDE, style: `display: grid; block-size: ${SIDE}px;` });
    yield* Effect.promise(() => vi.waitUntil(() => container.querySelector("[data-status='loaded']"), { timeout: 20_000 }));
    return yield* pixelsOf(page.getByRole('img').element());
});

const strokes = ({ at }: Effect.Success<ReturnType<typeof drawn>>, length: number, place: (step: number) => readonly [x: number, y: number]) => {
    const inked = Array.makeBy(Math.floor(length), (step) => step).filter((step) => {
        const [x, y] = place(step);
        return at(Math.floor(x), Math.floor(y))[0] < 128;
    });
    return Array.chop(inked, (steps) => {
        const run = Array.takeWhile(steps, (step, index) => step === steps[0] + index);
        return [{ middle: steps[0] + run.length / 2, thickness: run.length }, steps.slice(run.length)];
    });
};

const thicknessAt = (lines: ReturnType<typeof strokes>, middle: number) => lines.find((stroke) => Math.abs(stroke.middle - middle) <= 2)?.thickness ?? 0;

const rowOf = (height: number, lean: number) => {
    const distance = Math.hypot(1, 1, Math.tan(lean)) / Math.sin(HALF_VIEW);
    return SIDE / 2 - (height / (distance + height * Math.tan(lean))) * FOCAL;
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { state: 'contours', lean: 0 },
    { state: 'leaning', lean: Math.PI / 3 },
] as const)(
    'draws each line of a wall leaning $lean at its height and at one width, the line at the origin heavier',
    Effect.fnUntraced(function* ({ state, lean }) {
        const lines = strokes(yield* drawn(state), SIDE, (y) => [SIDE / 2, y]);

        [0.5, 0, -0.5].forEach((height) => {
            assert.approximately(thicknessAt(lines, rowOf(height, lean)), height === 0 ? 7.2 : 4, 1.25, `line at ${height}`);
        });
    }),
);

it.effect.each([
    { state: 'height', angle: Math.acos(0.8) },
    { state: 'distance', angle: 2 * Math.asin(0.35) },
    { state: 'stress', angle: 0.6 },
    { state: 'slope', angle: Math.PI / 6 },
    { state: 'draft', angle: 0.3 * Math.PI },
] as const)(
    'rings a globe where its $state is equal, at one width in every direction',
    Effect.fnUntraced(function* ({ state, angle }) {
        const picture = yield* drawn(state);
        const radius = (Math.sin(angle) / (Math.sqrt(3) / Math.sin(HALF_VIEW) / 1.6 - Math.cos(angle))) * FOCAL;

        [0, Math.PI / 4, Math.PI / 2].forEach((direction) => {
            const lines = strokes(picture, SIDE / 2, (step) => [SIDE / 2 + step * Math.cos(direction), SIDE / 2 + step * Math.sin(direction)]);
            assert.approximately(thicknessAt(lines, radius), 8, 1.25, `line toward ${direction}`);
        });
    }),
);

it.effect(
    'draws a line along each compass direction a globe faces, clockwise from north',
    Effect.fnUntraced(function* () {
        const radius = 120;
        const lines = strokes(yield* drawn('aspect'), 2 * Math.PI * radius, (step) => [SIDE / 2 + radius * Math.sin(step / radius), SIDE / 2 - radius * Math.cos(step / radius)]);

        Array.makeBy(6, (index) => (index / 3 + 1 / 12) * Math.PI * radius).forEach((middle, index) => {
            assert.approximately(thicknessAt(lines, middle), index === 0 ? 14.4 : 8, 2, `line ${index}`);
        });
        assert.lengthOf(lines, 6);
    }),
);

it.effect(
    'leaves a wall bare where its lines would cover it, all but the heavier ones',
    Effect.fnUntraced(function* () {
        const { at } = yield* drawn('crowded');

        assert.deepStrictEqual(Array.dedupe(Array.makeBy(60, (row) => at(SIDE / 2, 100 + row)[0])), [255]);
        assert.isBelow(at(SIDE / 2, SIDE / 2)[0], 50);
    }),
);
