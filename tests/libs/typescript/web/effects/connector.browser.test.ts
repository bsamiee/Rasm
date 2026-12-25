import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Connector } from '@rasm/web-effects/connector';
import { Paint } from '@rasm/web-effects/paint';
import { Array, Effect, Number, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ConnectorCases } from '#/connector.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const { component } = ConnectorCases.straight;

const Between = (minimum: number, maximum: number) => Schema.Finite.check(Schema.isBetween({ minimum, maximum }));

const ends = { from: { anchor: '--a' }, to: { anchor: '--b' }, width: 8, bend: 1, paint: [Paint.Solid({ color: 'accent-fill' })] } as const;

const halves = [
    Paint.Linear({
        angle: 90,
        stops: [
            { color: 'accent-fill', alpha: 0.5, position: 0.5 },
            { color: 'success-fill', alpha: 0.5, position: 0.5 },
        ],
    }),
] as const;

const mountConnector = Effect.fnUntraced(function* (link: Parameters<typeof Connector.make>[0], from: { readonly x: number; readonly y: number }, to: { readonly x: number; readonly y: number }) {
    yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); --color-success-fill: rgb(0 255 0); --color-canvas: rgb(255 255 255); }' });
    const page = yield* attachElement('main');
    page.setAttribute('style', 'inline-size: 320px');
    yield* BrowserHost.mountEffect(component, { link: Connector.make(link), from, to }, page, { head: false });
    return page;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { name: 'down to the right', from: { x: 20, y: 20 }, to: { x: 220, y: 180 } },
    { name: 'down to the left', from: { x: 220, y: 20 }, to: { x: 20, y: 180 } },
    { name: 'up to the right', from: { x: 20, y: 180 }, to: { x: 220, y: 20 } },
    { name: 'up to the left', from: { x: 220, y: 180 }, to: { x: 20, y: 20 } },
    { name: 'level', from: { x: 20, y: 100 }, to: { x: 220, y: 100 } },
    { name: 'level the other way', from: { x: 220, y: 100 }, to: { x: 20, y: 100 } },
])(
    'joins two elements $name by one line of full thickness, painted from the first to the second',
    Effect.fnUntraced(function* ({ from, to }) {
        const { at } = yield* pixelsOf(yield* mountConnector({ ...ends, paint: halves }, from, to));
        const column = (x: number) => Array.makeBy(240, (y) => at(x, y)).filter(([red, , blue]) => red !== 255 || blue !== 255);
        const beside = ({ x }: typeof from, toward: typeof from) => x + 20 + 24 * Math.sign(toward.x - x);
        const lines = [column(beside(from, to)), column(beside(to, from))];
        lines.forEach(({ length }) => assert.approximately(length, 10.5, 2.5));
        const [near = 0, far = 0] = lines.map((line) => (line[5]?.[0] ?? 0) - (line[5]?.[1] ?? 0));
        assert.approximately(near, 128, 20);
        assert.approximately(far, -128, 20);
    }, Effect.scoped),
);

it.live(
    'covers a line that is not drawn yet, from its end',
    Effect.fnUntraced(function* () {
        const { at } = yield* pixelsOf(yield* mountConnector({ ...ends, drawnShare: 0.5 }, { x: 220, y: 100 }, { x: 20, y: 100 }));
        assert.deepStrictEqual(
            [at(200, 120), at(100, 120)],
            [
                [255, 0, 0],
                [255, 255, 255],
            ],
        );
    }, Effect.scoped),
);

it.live(
    'runs a light of one length along the line, wherever it is steep',
    Effect.fnUntraced(function* () {
        const lit = Effect.fnUntraced(function* (share: number) {
            const { sample } = yield* pixelsOf(yield* mountConnector({ ...ends, beam: { size: 40, position: share } }, { x: 20, y: 20 }, { x: 220, y: 180 }));
            return sample(1).filter(([red, green]) => red === 255 && green === 0).length;
        }, Effect.scoped);
        const [flat = 0, steep = 0] = yield* Effect.forEach([0.15, 0.5], lit);
        assert.isAbove(flat, 200);
        assert.approximately(steep / flat, 1, 0.2);
    }, Effect.scoped),
);

it.live(
    'follows an end that moves, with no script of its own',
    Effect.fnUntraced(function* () {
        const page = yield* mountConnector(ends, { x: 20, y: 20 }, { x: 220, y: 180 });
        page.querySelector<HTMLElement>('a[href="#b"]')?.style.setProperty('top', '20px');
        const { at } = yield* pixelsOf(page);
        assert.deepStrictEqual(
            [at(140, 40), at(140, 120)],
            [
                [255, 0, 0],
                [255, 255, 255],
            ],
        );
    }, Effect.scoped),
);

it.live.prop(
    'draws a line whose ends are level, or all but level, exactly once at any fraction of a pixel',
    { start: Between(40, 120), drop: Schema.Literals([0, 0.01, -0.01, 0.3, -0.3, 0.5, -0.5, 0.7, -0.7]), width: Between(4, 9), blur: Between(0, 3), upright: Schema.Boolean },
    Effect.fnUntraced(function* ({ start, drop, width, blur, upright }) {
        const place = (along: number, across: number) => (upright ? { x: across, y: along } : { x: along, y: across });
        const paint = [Paint.Solid({ color: 'accent-fill', alpha: 0.5 })] as const;
        const { at } = yield* pixelsOf(yield* mountConnector({ ...ends, bend: 0, width, paint, glow: { blur, opacity: 0 } }, place(10, start), place(190, start + drop)));
        const { x, y } = place(120, Math.floor(start + drop / 2 + 20));
        assert.approximately(at(x, y)[1], 128, 3);
    }, Effect.scoped),
    { arbitrary: { runs: 24 } },
);

it.live.each([
    { heads: 'up', to: 44.75 },
    { heads: 'down', to: 45.75 },
])(
    'keeps a line at a fraction of a pixel within one pixel of its place, where it heads $heads',
    Effect.fnUntraced(function* ({ to }) {
        const { at } = yield* pixelsOf(yield* mountConnector({ ...ends, bend: 0, width: 4.5 }, { x: 10, y: 45.25 }, { x: 190, y: to }));
        const inked = Array.makeBy(20, (step) => ({ middle: 55.5 + step, share: 1 - at(120, 55 + step)[1] / 255 }));
        const total = Number.sumAll(inked.map(({ share }) => share));
        assert.approximately(Number.sumAll(inked.map(({ middle, share }) => middle * share)) / total, (45.25 + to) / 2 + 20, 1.05);
    }, Effect.scoped),
);

it.live(
    'ends where its elements are, whatever room it has beyond them and however round its host is',
    Effect.fnUntraced(function* () {
        const drawn = Effect.fnUntraced(function* (bleed: number, radius: number) {
            const page = yield* mountConnector({ ...ends, from: { anchor: '--a', x: 1 }, to: { anchor: '--b', x: 0 }, bleed }, { x: 20, y: 20 }, { x: 220, y: 180 });
            page.querySelector('section')?.style.setProperty('border-radius', `${radius}px`);
            return (yield* pixelsOf(page)).sample(1);
        }, Effect.scoped);
        const [plain, ...others] = yield* Effect.all([drawn(0, 0), drawn(40, 0), drawn(0, 120)]);
        assert.isAbove(plain.filter(([, green]) => green < 128).length, 1000);
        others.forEach((other) => assert.isBelow(Array.zipWith(plain, other, ([, left], [, right]) => Math.abs(left - right)).filter((apart) => apart > 32).length, 20));
    }, Effect.scoped),
);
