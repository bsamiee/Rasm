import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Pattern } from '@rasm/web-effects/pattern';
import { Array, Effect, Number, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const star = Pattern.make({
    cell: { width: 24, height: 18 },
    sites: [
        [0, 0],
        [0.5, 1],
    ],
    mark: { _tag: 'Star', points: 5, radius: 9, innerRatio: 0.5 },
    rotation: 20,
    skew: { x: 10, y: 0 },
});

const Tiled = Html.component({ name: 'Tiled', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.svg
            .attrs({ width: '200', height: '200' })
            .style({ display: 'block' })
            .children(star.view(h, 'stars', { ink: '#f00' }), h.rect.attrs({ width: '200', height: '200', fill: 'url(#stars)' })),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    {
        name: 'a grid of dots',
        pattern: { cell: { width: 20, height: 20 }, mark: { _tag: 'Dot', radius: 4 } },
        inked: [
            [10, 10],
            [150, 110],
        ],
        bare: [
            [20, 20],
            [100, 110],
        ],
    },
    {
        name: 'brick courses',
        pattern: {
            cell: { width: 40, height: 20 },
            sites: [
                [0, 0],
                [0.5, 1],
            ],
            mark: { _tag: 'Dot', radius: 6 },
        },
        inked: [
            [20, 10],
            [40, 30],
            [80, 30],
        ],
        bare: [
            [40, 10],
            [20, 30],
        ],
    },
    {
        name: 'marked cells of a wider period',
        pattern: {
            cell: { width: 20, height: 20 },
            sites: [
                [0, 0],
                [2, 1],
            ],
            period: { columns: 5, rows: 2 },
            mark: { _tag: 'Dot', radius: 6 },
        },
        inked: [
            [10, 10],
            [50, 30],
            [110, 10],
        ],
        bare: [
            [30, 10],
            [70, 30],
        ],
    },
    {
        name: 'a mark wider than its cell',
        pattern: { cell: { width: 20, height: 20 }, mark: { _tag: 'Dot', radius: 16 }, stroke: { width: 2 } },
        inked: [
            [25, 90],
            [34, 90],
        ],
        bare: [[30, 90]],
    },
    {
        name: 'a turned lattice',
        pattern: { cell: { width: 50, height: 20 }, mark: { _tag: 'Path', data: 'M-25 0H25' }, stroke: { width: 6 }, rotation: 90 },
        inked: [
            [10, 45],
            [30, 100],
        ],
        bare: [
            [20, 45],
            [40, 100],
        ],
    },
    {
        name: 'a star of 3 points',
        pattern: { cell: { width: 60, height: 60 }, mark: { _tag: 'Star', points: 3, radius: 24 } },
        inked: [
            [30, 12],
            [30, 38],
        ],
        bare: [
            [14, 14],
            [46, 14],
            [30, 50],
        ],
    },
] satisfies readonly { readonly name: string; readonly pattern: Parameters<(typeof Pattern)['make']>[0]; readonly inked: readonly (readonly [number, number])[]; readonly bare: readonly (readonly [number, number])[] }[])(
    'masks paint with $name',
    Effect.fnUntraced(function* ({ pattern, inked, bare }) {
        const element = yield* attachElement('div');
        Object.assign(element.style, { width: '160px', height: '120px', background: '#000', maskImage: Pattern.make(pattern).toCss() });
        const { at } = yield* pixelsOf(element);
        assert.deepStrictEqual(
            [...inked, ...bare].map(([x, y]) => at(x, y)),
            [...inked.map(() => [0, 0, 0] as const), ...bare.map(() => [255, 255, 255] as const)],
        );
    }),
);

it.effect.each(Array.cartesianWith([3, 4, 6] as const, [0, 6], (sides, gap) => ({ sides, gap })))(
    'packs shapes of $sides sides over an area with $gap px between their edges',
    Effect.fnUntraced(function* ({ sides, gap }) {
        const radius = 24;
        const page = yield* attachElement('main');
        page.setAttribute('style', `inline-size: 400px; block-size: 400px; background: #000; mask: ${Pattern.tessellate({ sides, radius, gap }).toCss()}`);
        const inked = (yield* pixelsOf(page)).sample(1).map(([red]) => 1 - red / 255);
        const share = (radius / (radius + gap / (2 * Math.cos(Math.PI / sides)))) ** 2;
        assert.approximately(Number.sumAll(inked) / inked.length, share, 0.03);
    }, Effect.scoped),
);

it.effect.each([{ sides: 3 }, { sides: 4 }, { sides: 6 }] as const)(
    'draws each edge two shapes of $sides sides share once',
    Effect.fnUntraced(function* ({ sides }) {
        const page = yield* attachElement('main');
        page.setAttribute('style', `inline-size: 400px; block-size: 400px; background: #000; mask: ${Pattern.tessellate({ sides, radius: 40, stroke: { width: 2, dashes: [3, 3] } }).toCss()}`);
        const inked = (yield* pixelsOf(page)).sample(1).map(([red]) => 1 - red / 255);
        const side = 80 * Math.sin(Math.PI / sides);
        const area = (sides * side * 40 * Math.cos(Math.PI / sides)) / 2;
        assert.approximately(Number.sumAll(inked) / inked.length, (sides * side) / 2 / area, 0.006);
    }, Effect.scoped),
);

it.effect(
    'draws the same marks as a pattern element of a page and as a CSS mask',
    Effect.fnUntraced(function* () {
        const masked = yield* attachElement('div');
        Object.assign(masked.style, { width: '200px', height: '200px', background: '#f00', mask: star.toCss() });
        const page = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Tiled, {}, page, { head: false });
        const drawing = yield* Effect.fromNullishOr(page.querySelector('svg'));
        const [mask, element] = yield* Effect.forEach([masked, drawing], (node) => Effect.map(pixelsOf(node), ({ sample }) => sample(1).map(([, green]) => green)));
        const off = Array.zipWith(mask ?? [], element ?? [], (left, right) => Math.abs(left - right));
        assert.strictEqual(off.length, 40_000);
        assert.isBelow(Number.sumAll(off) / off.length, 2);
    }, Effect.scoped),
);
