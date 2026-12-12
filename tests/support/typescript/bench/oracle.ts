import { ok } from 'node:assert/strict';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Array } from 'effect';
import type { BenchRegistration, BenchStorage } from 'vitest';
import { BenchEnvironment } from '#/bench/environment';

// --- [OPERATIONS] ----------------------------------------------------------------------

const verify = (label: string, condition: boolean, detail?: string): void => ok(condition, `Benchmark work oracle failed for "${label}"${detail === undefined ? '' : `: ${detail}`}`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Oracle = {
    verify,
    scale: <N extends string>(results: BenchStorage<N>, rows: Array.NonEmptyReadonlyArray<readonly Pick<BenchRegistration<NoInfer<N>>, 'name'>[]>): void =>
        Array.zip(Array.headNonEmpty(rows), Array.lastNonEmpty(rows)).forEach(([easy, hard]) => {
            const comparison = Sample.of(results.get(easy.name).latency.samples ?? []).compare(Sample.of(results.get(hard.name).latency.samples ?? []));
            verify(`${easy.name} < ${hard.name}`, BenchEnvironment.isSmoke() || (comparison.candidateMedian >= comparison.baselineMedian * 2 && comparison.pValue < 0.01), `p=${comparison.pValue}, medians ${comparison.baselineMedian} → ${comparison.candidateMedian}, minimum ratio 2`);
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
