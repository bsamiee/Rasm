import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Paint } from '@rasm/web-effects/paint';
import { PaintLayer } from '@rasm/web-effects/paint-layer';
import { Pattern } from '@rasm/web-effects/pattern';
import { Entrance } from '@rasm/web-motion/entrance';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, Schema } from 'effect';
import { Component, Mount } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { PaintLayerCases } from '#/paint-layer.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const picture = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1">
    <rect width="1" height="1" fill="red"/>
</svg>`;

const red = Paint.Solid({ color: 'accent-fill' });
const text = { area: PaintLayer.Area.Text(), paint: [red] } as const;

const { component } = PaintLayerCases.solid;

const Card = Html.component({ name: 'Card', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .style({ blockSize: '200px' })
            .onMount(Entrance({}).pipe(Mount.map(() => Component.noop)))
            .children(PaintLayer.view(h, { entrance: true, opacity: { follows: 'entrance', from: 0, to: 1 }, paint: [red] })),
});

const Word = Html.component({ name: 'Word', props: Schema.Struct({ layers: Schema.Array(PaintLayer), color: Schema.String }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const parts = ['H', h.span.style({ fontStyle: 'italic' }).children('I')] as const;
        return h.p.style({ margin: '0', inlineSize: '240px', padding: '8px 24px', font: 'bold 80px sans-serif', color: h.props.color }).children(...parts, ...h.props.layers.map((layer) => PaintLayer.view(h, layer, ...parts)));
    },
});

const surface = Effect.fnUntraced(function* (layers: readonly Parameters<typeof PaintLayer.make>[0][], signals: string) {
    yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); --color-neutral-text: rgb(0 0 0); }' });
    const page = yield* attachElement('main');
    page.setAttribute('style', 'inline-size: 320px; padding: 40px;');
    yield* BrowserHost.mountEffect(component, { layers: layers.map((layer) => PaintLayer.make(layer)), text: 'Harbour Library', radius: 0 }, page, { head: false });
    page.querySelectorAll<HTMLElement>('[data-effect]').forEach((drawing) => {
        drawing.setAttribute('style', `${drawing.getAttribute('style')} ${signals}`);
    });
    return page;
});

const written = Effect.fnUntraced(function* (color: string, layers: readonly Parameters<typeof PaintLayer.make>[0][]) {
    yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); }' });
    const page = yield* attachElement('main');
    yield* BrowserHost.mountEffect(Word, { color, layers: layers.map((layer) => PaintLayer.make(layer)) }, page, { head: false });
    return page;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    {
        name: 'a box and nothing around it',
        layer: { paint: [red] },
        signals: '',
        inked: [
            [4, 4],
            [316, 252],
        ],
        bare: [
            [-4, 128],
            [324, 128],
            [160, 260],
        ],
    },
    {
        name: 'a border and nothing inside it',
        layer: { paint: [red], area: PaintLayer.Area.Border({ width: 10 }) },
        signals: '',
        inked: [
            [5, 128],
            [160, 5],
            [315, 128],
            [160, 251],
        ],
        bare: [
            [15, 128],
            [160, 15],
            [60, 60],
        ],
    },
    {
        name: 'the place of the border a phase has reached',
        layer: { paint: [red], area: PaintLayer.Area.Border({ width: 10, beam: { size: 40, position: { follows: 'phase', from: 0, to: 0.5 } } }) },
        signals: '--phase: 0.5',
        inked: [
            [280, 4],
            [296, 4],
        ],
        bare: [
            [160, 4],
            [5, 128],
            [288, 16],
        ],
    },
    {
        name: 'cells of a pattern',
        layer: { paint: [red], mask: [Pattern.make({ cell: { width: 40, height: 40 }, mark: { _tag: 'Dot', radius: 10 } })] },
        signals: '',
        inked: [
            [20, 20],
            [60, 100],
        ],
        bare: [
            [40, 40],
            [80, 100],
        ],
    },
    {
        name: 'where the pointer is',
        layer: { paint: [Paint.Radial({ center: { x: { follows: 'pointer-x', from: 0, to: 1 }, y: 0.25 }, radius: { pixels: 30 }, stops: [{ color: 'accent-fill' }, { color: 'accent-fill', position: 0.9 }, { color: 'accent-fill', alpha: 0, position: 0.9 }] })] },
        signals: '--pointer-x: -0.5',
        inked: [
            [80, 64],
            [100, 64],
        ],
        bare: [
            [160, 64],
            [80, 100],
        ],
    },
    {
        name: 'a fade toward two sides',
        layer: { paint: [red], mask: Paint.fadeEdges({ x: 0.25 }) },
        signals: '',
        inked: [
            [81, 4],
            [238, 252],
        ],
        bare: [
            [-1, 128],
            [321, 128],
        ],
    },
    {
        name: 'a picture whose address holds quotes and lines',
        layer: { paint: [Paint.Image({ href: `data:image/svg+xml,${picture}`, center: { x: 0.5, y: 0.5 }, size: 'cover' })] },
        signals: '',
        inked: [
            [4, 4],
            [316, 252],
        ],
        bare: [[-4, 128]],
    },
    {
        name: 'a glow that leaves the box',
        layer: { paint: [red], glow: { blur: 0.1 }, bleed: 20 },
        signals: '',
        inked: [
            [4, 4],
            [316, 252],
        ],
        bare: [[-10, 128]],
    },
] satisfies readonly { readonly name: string; readonly layer: Parameters<typeof PaintLayer.make>[0]; readonly signals: string; readonly inked: readonly (readonly [number, number])[]; readonly bare: readonly (readonly [number, number])[] }[])(
    'paints $name',
    Effect.fnUntraced(function* ({ layer, signals, inked, bare }) {
        const { at } = yield* pixelsOf(yield* surface([layer], signals));
        assert.deepStrictEqual(
            [...inked, ...bare].map(([x, y]) => at(x + 40, y + 40)),
            [...inked.map(() => [255, 0, 0] as const), ...bare.map(() => [255, 255, 255] as const)],
        );
    }, Effect.scoped),
);

it.live(
    'spreads a glow past the box, fading outward',
    Effect.fnUntraced(function* () {
        const { at } = yield* pixelsOf(yield* surface([{ paint: [red], glow: { blur: 8 } }], ''));
        const [close, far, away] = [-3, -10, -36].map((x) => at(x + 40, 168)[1]);
        assert.isTrue(close !== undefined && far !== undefined && close < far && far < 255, `${close} ${far}`);
        assert.strictEqual(away, 255);
    }, Effect.scoped),
);

it.live.each([
    { stack: 'under', multiplied: [0, 0, 0] },
    { stack: 'over', multiplied: [0, 0, 0] },
] as const)(
    'blends with the background of its host, $stack its content',
    Effect.fnUntraced(function* ({ stack, multiplied }) {
        const page = yield* surface([{ paint: [red], blend: 'multiply', stack }], '');
        page.querySelector('section')?.style.setProperty('background', 'rgb(0 255 0)');
        assert.deepStrictEqual((yield* pixelsOf(page)).at(60, 60), multiplied);
    }, Effect.scoped),
);

it.live.each([{ stack: 'under' }, { stack: 'over' }] as const)(
    'leaves the link under the pointer, $stack its content',
    Effect.fnUntraced(function* ({ stack }) {
        const page = yield* surface([{ paint: [red], stack }], '');
        const { x, y, width, height } = page.querySelector('a')?.getBoundingClientRect() ?? new DOMRect();
        assert.strictEqual(document.elementFromPoint(x + width / 2, y + height / 2)?.textContent, 'Harbour Library');
    }, Effect.scoped),
);

it.live(
    'keeps the text of its host readable above an opaque paint',
    Effect.fnUntraced(function* () {
        const page = yield* surface([{ paint: [red] }], '');
        const { x, y, width, height } = page.querySelector('a')?.getBoundingClientRect() ?? new DOMRect();
        const from = page.getBoundingClientRect();
        const { at } = yield* pixelsOf(page);
        const row = Array.makeBy(Math.floor(width), (step) => at(x - from.x + step, y - from.y + height / 2));
        assert.isTrue(row.some(([red_]) => red_ < 200));
    }, Effect.scoped),
);

it.live(
    'paints the letters it is given, exactly where its host would draw them, and glows around them',
    Effect.fnUntraced(function* () {
        const inked = (color: string, layers: Parameters<typeof written>[1]) =>
            written(color, layers).pipe(
                Effect.flatMap(pixelsOf),
                Effect.map(({ sample }) => sample(1).map(([, green]) => green < 128)),
                Effect.scoped,
            );
        const own = yield* inked('rgb(255 0 0)', []);
        const painted = yield* inked('transparent', [text]);
        const lit = yield* inked('transparent', [{ ...text, glow: { blur: 4 } }]);
        const count = (pixels: readonly boolean[]) => pixels.filter(Boolean).length;
        assert.isAbove(count(own), 1000);
        assert.isBelow(count(own.map((inside, index) => inside !== painted[index])), count(own) / 50);
        assert.isAbove(count(lit), count(own) * 1.05);
    }, Effect.scoped),
);

it.live(
    'leaves one copy of its text to a person who selects and copies it',
    Effect.fnUntraced(function* () {
        const page = yield* written('transparent', [{ ...text, glow: { blur: 4 } }]);
        const selection = yield* Effect.fromNullishOr(getSelection());
        selection.selectAllChildren(page);
        assert.strictEqual(selection.toString().trim(), 'HI');
    }, Effect.scoped),
);

it.live(
    'waits with its host until a reader reaches it, and comes in from there',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
        const gap = yield* attachElement('div');
        gap.style.blockSize = '4000px';
        const page = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Card, {}, page, { head: false });
        const drawing = yield* Effect.fromNullishOr(page.querySelector('[data-effect] > *'));
        const opacity = () => globalThis.Number(getComputedStyle(drawing).opacity);
        const becomes = (value: number) => Effect.promise(() => expect.poll(opacity, { timeout: 5000 }).toBe(value));
        yield* becomes(0);
        yield* Effect.sleep('200 millis');
        assert.strictEqual(opacity(), 0);
        page.scrollIntoView();
        yield* becomes(1);
    }, Effect.scoped),
);

it.live(
    'gives the blur of a backdrop up for the color of the page where a person asks for more contrast',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ contrast: 'more' });
        const page = yield* surface([{ backdrop: { blur: 16 }, stack: 'over' }], '--color-canvas: rgb(0 0 255);');
        page.querySelector('section')?.style.setProperty('background', 'repeating-linear-gradient(90deg, #000 0 8px, #fff 8px 16px)');
        const { at } = yield* pixelsOf(page);
        assert.deepStrictEqual(
            [at(60, 60), at(68, 60)],
            [
                [0, 0, 255],
                [0, 0, 255],
            ],
        );
    }, Effect.scoped),
);

it.live.each((['oklab', 'oklch', 'oklch longer hue', 'oklch increasing hue', 'oklch decreasing hue', 'display-p3', 'display-p3-linear', 'srgb', 'srgb-linear'] as const).map((interpolation) => ({ interpolation })))(
    'eases from stop to stop through the colors between them, in $interpolation',
    Effect.fnUntraced(function* ({ interpolation }) {
        const parts = [
            { from: 'rgb(170 110 110)', to: 'rgb(110 160 110)', start: 0, length: 80 },
            { from: 'rgb(110 160 110)', to: 'rgb(110 120 170)', start: 80, length: 80 },
            { from: 'rgb(110 120 170)', to: 'rgb(180 170 120)', start: 160, length: 160 },
        ] as const;
        const color = (css: string) => ({ toCss: () => css });
        const eased = yield* attachElement('div');
        const image = Paint.toCss(Paint.Linear({ angle: 90, interpolation, eased: true, stops: [{ color: color(parts[0].from) }, { color: color(parts[1].from) }, { color: color(parts[2].from), position: 0.5 }, { color: color(parts[2].to) }] }));
        eased.setAttribute('style', `inline-size: 320px; block-size: 4px; background: ${image}`);
        const mixed = yield* attachElement('div');
        mixed.setAttribute('style', 'display: flex; inline-size: 320px; block-size: 4px');
        mixed.innerHTML = parts.flatMap(({ from, to, length }) => Array.makeBy(length, (step) => `<i style="flex: none; inline-size: 1px; background: color-mix(in ${interpolation}, ${from}, ${to} ${50 * (1 - Math.cos((Math.PI * (step + 0.5)) / length))}%)"></i>`)).join('');
        const [drawn = [], expected = []] = yield* Effect.forEach([eased, mixed], (element) => Effect.map(pixelsOf(element), ({ sample }) => sample(1).slice(320, 640)));
        const strays = drawn.filter((pixel, x) => {
            const near = expected.slice(Math.max(0, x - 1), x + 2);
            return pixel.some((level, channel) => near.every((other) => (other[channel] ?? 0) < level - 6) || near.every((other) => (other[channel] ?? 0) > level + 6));
        });
        assert.deepStrictEqual(strays, []);
    }, Effect.scoped),
);
