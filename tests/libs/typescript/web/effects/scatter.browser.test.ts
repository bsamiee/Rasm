import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Paint } from '@rasm/web-effects/paint';
import { Scatter } from '@rasm/web-effects/scatter';
import { Array, Effect, Number, Order } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ScatterCases } from '#/scatter.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const { component } = ScatterCases.orbit;

const scattered = Effect.fnUntraced(function* (marks: Parameters<typeof Scatter.make>[0], signals: string) {
    const page = yield* attachElement('main');
    page.style.inlineSize = '320px';
    yield* BrowserHost.mountEffect(component, { marks: Scatter.make(marks), paint: Paint.Solid({ color: 'accent-fill' }), ratio: 1, radius: 0, mask: [] }, page, { head: false });
    const drawing = yield* Effect.fromNullishOr(page.querySelector<HTMLElement>('[data-effect]'));
    drawing.setAttribute('style', `${drawing.getAttribute('style')} ${signals}`);
    return {
        drawing,
        centers: () => {
            const from = page.getBoundingClientRect();
            return Array.fromIterable(page.querySelectorAll('i')).map((mark) => {
                const { x, y, width, height } = mark.getBoundingClientRect();
                return [Math.round(x + width / 2 - from.x), Math.round(y + height / 2 - from.y)] as const;
            });
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { name: 'where they start', marks: { count: 1, x: 0.25, y: 0.75 }, signals: '', centers: [[80, 192]] },
    { name: 'a quarter of the way along their heading', marks: { count: 1, travel: 100 }, signals: '--phase: 0.25', centers: [[185, 128]] },
    { name: 'down, at a heading of 90 degrees', marks: { count: 1, heading: 90, travel: 100 }, signals: '--phase: 0.25', centers: [[160, 153]] },
    {
        name: 'around a circle by rank',
        marks: { count: 4, heading: { first: 0, last: 360 }, radius: 50 },
        signals: '',
        centers: [
            [210, 128],
            [160, 178],
            [110, 128],
            [160, 78],
        ],
    },
    { name: 'along an arc', marks: { count: 1, radius: 100, sweep: 90 }, signals: '--phase: 0.5', centers: [[231, 199]] },
    { name: 'slowed by drag', marks: { count: 1, travel: 100, drag: 2 }, signals: '--phase: 0.5', centers: [[192, 128]] },
    { name: 'pulled down by gravity', marks: { count: 1, gravity: 160 }, signals: '--phase: 0.5', centers: [[160, 148]] },
    { name: 'at a steady fall through what drags them', marks: { count: 1, gravity: 1000, drag: 20 }, signals: '--phase: 0.5', centers: [[160, 151]] },
    { name: 'at a new place in a new life', marks: { count: 1, x: 0.25, cycles: 2, hop: 0.5 }, signals: '--phase: 0.75', centers: [[240, 128]] },
    { name: 'toward the pointer', marks: { count: 1, pull: 30 }, signals: '--pointer-present: 1; --pointer-x: 1; --pointer-y: -0.5', centers: [[190, 113]] },
    { name: 'in the second of 2 lives', marks: { count: 1, travel: 100, cycles: 2, offset: 0.25 }, signals: '--phase: 0.5', centers: [[185, 128]] },
] satisfies readonly { readonly name: string; readonly marks: Parameters<typeof Scatter.make>[0]; readonly signals: string; readonly centers: readonly (readonly [number, number])[] }[])(
    'places marks $name',
    Effect.fnUntraced(function* ({ marks, signals, centers }) {
        assert.deepStrictEqual((yield* scattered(marks, signals)).centers(), centers);
    }, Effect.scoped),
);

it.live(
    'gives each mark a chance of its own and keeps it while a phase runs',
    Effect.fnUntraced(function* () {
        const { drawing, centers } = yield* scattered({ count: 40, x: { least: 0.25, most: 0.75 }, size: 4 }, '');
        const first = centers();
        drawing.style.setProperty('--phase', '0.6');
        assert.deepStrictEqual(centers(), first);
        const [least = 0, ...rest] = Array.sort(
            first.map(([x]) => x),
            Order.Number,
        );
        assert.isTrue(least >= 80 && (rest.at(-1) ?? 0) <= 240);
        assert.isAbove(new Set(rest).size, 20);
    }, Effect.scoped),
);

it.live(
    'shows a mark between its appearance and its end alone',
    Effect.fnUntraced(function* () {
        const { drawing } = yield* scattered({ count: 1, appear: 0.5, fade: 0.25 }, '');
        const mark = drawing.querySelector('i');
        const seen = [0, 0.25, 0.6, 0.875, 1].map((phase) => {
            drawing.style.setProperty('--phase', `${phase}`);
            return mark === null ? 1 : Number.round(globalThis.Number(getComputedStyle(mark).opacity), 2);
        });
        assert.deepStrictEqual(seen, [0, 0.5, 1, 0.5, 0]);
    }, Effect.scoped),
);

it.live(
    'shows a mark from its birth to the end of its life',
    Effect.fnUntraced(function* () {
        const { drawing, centers } = yield* scattered({ count: 1, travel: 100, birth: 0.25, life: 0.5 }, '');
        const mark = drawing.querySelector('i');
        const seen = [0.2, 0.5, 0.8].map((phase) => {
            drawing.style.setProperty('--phase', `${phase}`);
            return [mark === null ? 1 : globalThis.Number(getComputedStyle(mark).opacity), centers()[0]?.[0]];
        });
        assert.deepStrictEqual(seen, [
            [0, 160],
            [1, 210],
            [0, 260],
        ]);
    }, Effect.scoped),
);
