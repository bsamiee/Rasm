import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import type { CDPSession } from '@vitest/browser-playwright';
import { Effect } from 'effect';
import { cdp } from 'vitest/browser';
import { drawChart } from '#/fixtures/drawn-chart';
import { samples } from '#/fixtures/samples';
import { ScatterCases } from '#/scatter.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'lays the page out in no frame while old marks fade into new ones',
    Effect.fnUntraced(function* () {
        const { act, container, root } = yield* drawChart(ScatterCases.symbols);
        const session: CDPSession = cdp();
        const layouts = Effect.map(
            Effect.promise(() => session.send('Performance.getMetrics')),
            ({ metrics }) => metrics.find(({ name }) => name === 'LayoutCount')?.value ?? 0,
        );
        const fades = () => container.getAnimations({ subtree: true });
        yield* Effect.promise(() => session.send('Performance.enable'));
        yield* act(() => {
            root.send({ _tag: 'Supplied', data: { rows: samples(50) } });
            return vi.waitFor(() => assert.lengthOf(fades(), 2));
        });
        const before = yield* layouts;
        yield* Effect.forEach(fades(), ({ finished }) => Effect.promise(() => finished), { concurrency: 'unbounded', discard: true });

        assert.isAtMost((yield* layouts) - before, 1);
    }),
);
