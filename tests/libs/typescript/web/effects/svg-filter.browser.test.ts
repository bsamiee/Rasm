import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { SvgFilter } from '@rasm/web-effects/svg-filter';
import { Effect } from 'effect';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { SvgFilterCases } from '#/svg-filter.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    {
        state: 'unchanged',
        greens: [
            [70, 0],
            [104, 255],
            [30, 255],
        ],
    },
    {
        state: 'joined',
        greens: [
            [70, 0],
            [104, 0],
            [30, 255],
        ],
    },
    {
        state: 'haloed',
        greens: [
            [70, 0],
            [120, 200],
            [30, 200],
        ],
    },
    {
        state: 'outlined',
        greens: [
            [70, 255],
            [36, 0],
            [30, 255],
        ],
    },
] as const)(
    'draws two dots as $state',
    Effect.fnUntraced(function* ({ state, greens }) {
        yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); }' });
        const { container } = yield* openCase(SvgFilterCases[state]);
        const { at } = yield* pixelsOf(container);
        greens.forEach(([x, green]) => assert.approximately(at(x, 70)[1], green, 45, `at ${x}`));
    }, Effect.scoped),
);

it.effect(
    'is whole in server markup and kept by hydration',
    Effect.fnUntraced(function* () {
        const { adopted, container } = yield* Ssr.ssr(SvgFilterCases.haloed.component, { filter: SvgFilter.make({ blur: 14, combine: { _tag: 'Behind' } }), gap: 40 });
        assert.include(adopted, '/SvgFilter');
        assert.strictEqual(container.querySelector('filter')?.childElementCount, 4);
    }, Effect.provide(TestHost.layer())),
);
