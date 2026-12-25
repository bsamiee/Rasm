import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Pattern } from '@rasm/web-effects/pattern';
import { Effect } from 'effect';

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
        pattern: { cell: { width: 50, height: 20 }, mark: { _tag: 'Outline', data: 'M-25 0H25' }, stroke: { width: 6 }, rotation: 90 },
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
