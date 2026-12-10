import { ok } from 'node:assert/strict';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Array, Option, Schema } from 'effect';
import type { BenchRegistration, BenchStorage } from 'vitest';
import { BenchEnvironment } from '#/bench/environment';

// --- [MODELS] --------------------------------------------------------------------------

const MinimumRatio = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(2));

// --- [OPERATIONS] ----------------------------------------------------------------------

const verify = (label: string, condition: boolean, detail?: string): void => ok(condition, `Benchmark work oracle failed for "${label}"${detail === undefined ? '' : `: ${detail}`}`);

const separate = <N extends string>(results: BenchStorage<N>, { easy, hard, minimumRatio }: { readonly easy: NoInfer<N>; readonly hard: NoInfer<N>; readonly minimumRatio: number }): void => {
    const ratio = Schema.decodeSync(MinimumRatio)(minimumRatio);
    const base = Sample.of(results.get(easy).latency.samples ?? []);
    const candidate = Sample.of(results.get(hard).latency.samples ?? []);
    const comparison = base.compare(candidate);
    verify(`${easy} < ${hard}`, BenchEnvironment.isSmoke() || (comparison.candidateMedian > 0 && comparison.candidateMedian >= comparison.baselineMedian * ratio && comparison.pValue < 0.01), `p=${comparison.pValue}, medians ${comparison.baselineMedian} → ${comparison.candidateMedian}, minimum ratio ${ratio}`);
};

const Oracle = {
    verify,
    separate,
    scale: <N extends string>(results: BenchStorage<N>, registrations: readonly Pick<BenchRegistration<NoInfer<N>>, 'name'>[], minimumRatio = 2): void => {
        const [easy, hard] = Option.getOrThrow(Option.all([Array.head(registrations), Array.last(registrations)]));
        verify('distinct workload sizes', easy.name !== hard.name);
        separate(results, { easy: easy.name, hard: hard.name, minimumRatio });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
