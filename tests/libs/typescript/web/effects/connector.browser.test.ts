import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Connector } from '@rasm/web-effects/connector';
import { Paint } from '@rasm/web-effects/paint';
import { Effect } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ConnectorCases } from '#/connector.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const { component } = ConnectorCases.straight;

const ends = { from: { anchor: '--a' }, to: { anchor: '--b' }, width: 8, paint: [Paint.Solid({ color: 'accent-fill' })] } as const;

const linked = Effect.fnUntraced(function* (link: Parameters<typeof Connector.make>[0], from: { readonly x: number; readonly y: number }, to: { readonly x: number; readonly y: number }) {
    yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); --color-canvas: rgb(255 255 255); }' });
    const page = yield* attachElement('main');
    page.setAttribute('style', 'inline-size: 320px');
    yield* BrowserHost.mountEffect(component, { link: Connector.make(link), from, to }, page, { head: false });
    return page;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    {
        name: 'down to the right',
        link: ends,
        from: { x: 20, y: 20 },
        to: { x: 220, y: 180 },
        inked: [
            [140, 120],
            [90, 80],
        ],
        bare: [
            [140, 60],
            [90, 160],
        ],
    },
    {
        name: 'up to the right',
        link: { ...ends, rises: true },
        from: { x: 20, y: 180 },
        to: { x: 220, y: 20 },
        inked: [
            [140, 120],
            [90, 160],
        ],
        bare: [
            [90, 80],
            [190, 160],
        ],
    },
    {
        name: 'straight across',
        link: ends,
        from: { x: 20, y: 100 },
        to: { x: 220, y: 100 },
        inked: [
            [140, 120],
            [90, 120],
        ],
        bare: [
            [140, 106],
            [140, 134],
        ],
    },
    {
        name: 'out of one side level and into the other',
        link: { ...ends, bend: 1 },
        from: { x: 20, y: 20 },
        to: { x: 220, y: 180 },
        inked: [
            [140, 120],
            [70, 46],
        ],
        bare: [
            [90, 80],
            [190, 160],
        ],
    },
    {
        name: 'from the bottom of one to the top of the other',
        link: { ...ends, from: { anchor: '--a', y: 1 }, to: { anchor: '--b', y: 0 } },
        from: { x: 100, y: 10 },
        to: { x: 100, y: 190 },
        inked: [
            [120, 60],
            [120, 180],
        ],
        bare: [
            [108, 120],
            [132, 120],
        ],
    },
] satisfies readonly {
    readonly name: string;
    readonly link: Parameters<typeof Connector.make>[0];
    readonly from: { readonly x: number; readonly y: number };
    readonly to: { readonly x: number; readonly y: number };
    readonly inked: readonly (readonly [number, number])[];
    readonly bare: readonly (readonly [number, number])[];
}[])(
    'joins two elements $name',
    Effect.fnUntraced(function* ({ link, from, to, inked, bare }) {
        const { at } = yield* pixelsOf(yield* linked(link, from, to));
        assert.deepStrictEqual(
            [...inked, ...bare].map(([x, y]) => at(x, y)),
            [...inked.map(() => [255, 0, 0] as const), ...bare.map(() => [255, 255, 255] as const)],
        );
    }, Effect.scoped),
);

it.live(
    'follows an end that moves, with no script of its own',
    Effect.fnUntraced(function* () {
        const page = yield* linked(ends, { x: 20, y: 20 }, { x: 220, y: 180 });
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
