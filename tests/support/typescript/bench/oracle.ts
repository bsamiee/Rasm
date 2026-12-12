import { Array } from 'effect';
import { type Bench, type BenchRegistration, type BenchRunOptions, expect } from 'vitest';
import { BenchEnvironment } from '#/bench/environment';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Oracle = {
    scale: async <N extends string>(bench: Bench, rows: Array.NonEmptyReadonlyArray<readonly BenchRegistration<N>[]>, options: BenchRunOptions = {}): Promise<void> => {
        const results = await bench.compare(...rows.flat(), options);
        (BenchEnvironment.isSmoke() ? [] : Array.zip(Array.headNonEmpty(rows), Array.lastNonEmpty(rows))).forEach(([easy, hard]) => expect(results.get(hard.name), `${hard.name} against ${easy.name}`).toBeSlowerThan(results.get(easy.name), { delta: 1 }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
