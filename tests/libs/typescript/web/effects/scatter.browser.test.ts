import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Paint } from '@rasm/web-effects/paint';
import { Scatter } from '@rasm/web-effects/scatter';
import { Array, Effect, Number, Order, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ScatterCases } from '#/scatter.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const { component } = ScatterCases.orbit;

const Between = (minimum: number, maximum: number) => Schema.Finite.check(Schema.isBetween({ minimum, maximum }));

const mountScatter = Effect.fnUntraced(function* (marks: Parameters<typeof Scatter.make>[0], signals: string) {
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
    { name: 'beyond the edges of the box', marks: { count: 1, x: 1.25, y: -0.25 }, signals: '', centers: [[400, -64]] },
    { name: 'on past the nearest edge of the box', marks: { count: 1, x: 0.9, travel: 100 }, signals: '--phase: 0.5', centers: [[338, 128]] },
    { name: 'at the end of the last of 2 lives', marks: { count: 1, x: 0.25, travel: 100, cycles: 2, hop: 0.5 }, signals: '--phase: 1', centers: [[340, 128]] },
    { name: 'at a new place in a new life', marks: { count: 1, x: 0.25, cycles: 2, hop: 0.5 }, signals: '--phase: 0.75', centers: [[240, 128]] },
    { name: 'toward the pointer', marks: { count: 1, pull: 30 }, signals: '--pointer-presence: 1; --pointer-x: 1; --pointer-y: -0.5', centers: [[190, 113]] },
    { name: 'in the second of 2 lives', marks: { count: 1, travel: 100, cycles: 2, offset: 0.25 }, signals: '--phase: 0.5', centers: [[185, 128]] },
] satisfies readonly { readonly name: string; readonly marks: Parameters<typeof Scatter.make>[0]; readonly signals: string; readonly centers: readonly (readonly [number, number])[] }[])(
    'places marks $name',
    Effect.fnUntraced(function* ({ marks, signals, centers }) {
        assert.deepStrictEqual((yield* mountScatter(marks, signals)).centers(), centers);
    }, Effect.scoped),
);

it.live.prop(
    'moves a mark as drag slows it and gravity pulls it, from no drag at all to a steady fall',
    { drag: Schema.Literals([0, 0.01, 0.3, 2, 20]), travel: Between(0, 150), gravity: Between(0, 400), phase: Between(0, 1) },
    Effect.fnUntraced(function* ({ drag, travel, gravity, phase }) {
        const [[x, y] = [0, 0]] = (yield* mountScatter({ count: 1, travel, drag, gravity }, `--phase: ${phase}`)).centers();
        const step = phase / 2000;
        const lasting = Math.exp(-drag * step);
        const sinking = Array.scan(Array.range(1, 2000), 0, (speed) => speed * lasting + gravity * step * Math.sqrt(lasting));
        const far = Number.sumAll(Array.makeBy(2000, (index) => travel * step * lasting ** (index + 0.5)));
        const fall = Number.sumAll(sinking) * step;
        assert.approximately(x, 160 + far, 1);
        assert.approximately(y, 128 + fall, 1);
    }, Effect.scoped),
    { arbitrary: { runs: 40 } },
);

it.live(
    'keeps the places and headings of its marks in a page that reads from right to left',
    Effect.fnUntraced(function* () {
        const { drawing, centers } = yield* mountScatter({ count: 1, x: 0.25, travel: 100 }, '--phase: 0.5');
        drawing.dir = 'rtl';
        assert.deepStrictEqual(centers(), [[130, 128]]);
    }, Effect.scoped),
);

it.live(
    'gives each mark a chance of its own and keeps it while a phase runs',
    Effect.fnUntraced(function* () {
        const { drawing, centers } = yield* mountScatter({ count: 40, x: { least: 0.25, most: 0.75 }, size: 4, heading: { least: 0, most: 360 }, radius: { least: 10, most: 20 } }, '');
        const first = centers();
        drawing.style.setProperty('--phase', '0.6');
        assert.deepStrictEqual(centers(), first);
        const [least = 0, ...rest] = Array.sort(
            first.map(([x]) => x),
            Order.Number,
        );
        assert.isTrue(least >= 60 && (rest.at(-1) ?? 0) <= 260);
        assert.isAbove(new Set(rest).size, 20);
    }, Effect.scoped),
);

it.live(
    'shows a mark between its appearance and its end alone',
    Effect.fnUntraced(function* () {
        const { drawing } = yield* mountScatter({ count: 1, fadeIn: 0.5, fadeOut: 0.25 }, '');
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
        const { drawing, centers } = yield* mountScatter({ count: 1, travel: 100, birth: 0.25, life: 0.5 }, '');
        const mark = drawing.querySelector('i');
        const seen = [0.2, 0.25, 0.5, 0.75, 0.8].map((phase) => {
            drawing.style.setProperty('--phase', `${phase}`);
            return [mark === null ? 1 : globalThis.Number(getComputedStyle(mark).opacity), centers()[0]?.[0]];
        });
        assert.deepStrictEqual(seen, [
            [0, 160],
            [1, 160],
            [1, 210],
            [1, 260],
            [0, 260],
        ]);
    }, Effect.scoped),
);
