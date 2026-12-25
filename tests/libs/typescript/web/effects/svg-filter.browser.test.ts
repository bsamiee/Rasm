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
    { state: 'unchanged', middle: 104, between: 255, beside: 255 },
    { state: 'joined', middle: 104, between: 0, beside: 255 },
    { state: 'haloed', middle: 120, between: 200, beside: 200 },
] as const)(
    'draws two dots as $state',
    Effect.fnUntraced(function* ({ state, middle, between, beside }) {
        yield* attachElement('style', { textContent: ':root { --color-accent-fill: rgb(255 0 0); }' });
        const { container } = yield* openCase(SvgFilterCases[state]);
        const { at } = yield* pixelsOf(container);
        assert.approximately(at(middle, 70)[1], between, 45);
        assert.approximately(at(30, 70)[1], beside, 45);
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
