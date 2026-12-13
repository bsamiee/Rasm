import { Array } from 'effect';
import { type Bench, type BenchRegistration, type BenchRunOptions, expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Oracle = {
    scale: async <N extends string>(bench: Bench, rows: Array.NonEmptyReadonlyArray<readonly BenchRegistration<N>[]>, { ratio = 2, ...options }: BenchRunOptions & { readonly ratio?: number } = {}): Promise<void> => {
        const results = await bench.compare(...rows.flat(), options);
        Array.zip(Array.headNonEmpty(rows), Array.lastNonEmpty(rows))
            .map(([small, large]) => ({ small, large, measured: results.get(small.name), grown: results.get(large.name) }))
            .filter(({ measured, grown }) => measured.latency.samplesCount > 1 && grown.latency.samplesCount > 1)
            .forEach(({ small, large, measured, grown }) => expect(grown, `${large.name} against ${small.name}`).toBeSlowerThan(measured, { delta: ratio - 1 }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
