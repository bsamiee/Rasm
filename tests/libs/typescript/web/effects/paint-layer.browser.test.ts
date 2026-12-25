import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Paint } from '@rasm/web-effects/paint';
import { PaintLayer } from '@rasm/web-effects/paint-layer';
import { Pattern } from '@rasm/web-effects/pattern';
import { Effect } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { PaintLayerCases } from '#/paint-layer.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const { component } = PaintLayerCases.solid;

const red = Paint.Solid({ color: 'accent-fill' });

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
        layer: { paint: [red], area: PaintLayer.Area.Border({ width: 10 }), along: { size: 40, at: { follows: 'phase', from: 0, to: 0.5 } } },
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
        layer: { paint: [Paint.Radial({ center: { x: { follows: 'pointer-x', from: 0, to: 1 }, y: 0.25 }, radius: { pixels: 30 }, stops: [{ color: 'accent-fill' }, { color: 'accent-fill', at: 0.9 }, { color: 'accent-fill', alpha: 0, at: 0.9 }] })] },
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
        const row = Array.from({ length: Math.floor(width) }, (_, step) => at(x - from.x + step, y - from.y + height / 2));
        assert.isTrue(row.some(([red_]) => red_ < 200));
    }, Effect.scoped),
);
