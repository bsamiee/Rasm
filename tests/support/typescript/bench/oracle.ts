import { ok } from 'node:assert/strict';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Array, Option, Schema } from 'effect';
import type { BenchRegistration, BenchStorage } from 'vitest';
import { BenchEnvironment } from '#/bench/environment';

// --- [MODELS] --------------------------------------------------------------------------

const MinimumRatio = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(2));

// --- [OPERATIONS] ----------------------------------------------------------------------

const verify = (label: string, condition: boolean, detail?: string): void => ok(condition, `Benchmark work oracle failed for "${label}"${detail === undefined ? '' : `: ${detail}`}`);

const separate = ({ easy, hard, minimumRatio }: { readonly easy: { readonly name: string; readonly samples: readonly number[] }; readonly hard: { readonly name: string; readonly samples: readonly number[] }; readonly minimumRatio: number }): void => {
    const ratio = Schema.decodeSync(MinimumRatio)(minimumRatio);
    const comparison = Sample.of(easy.samples).compare(Sample.of(hard.samples));
    verify(
        `${easy.name} < ${hard.name}`,
        BenchEnvironment.isSmoke() || (comparison.candidateMedian > 0 && comparison.candidateMedian >= comparison.baselineMedian * ratio && comparison.pValue < 0.01),
        `p=${comparison.pValue}, medians ${comparison.baselineMedian} → ${comparison.candidateMedian}, minimum ratio ${ratio}`,
    );
};

const Oracle = {
    verify,
    separate,
    scale: <N extends string>(results: BenchStorage<N>, registrations: readonly Pick<BenchRegistration<NoInfer<N>>, 'name'>[], minimumRatio = 2): void => {
        const [easy, hard] = Option.getOrThrow(Option.all([Array.head(registrations), Array.last(registrations)]));
        verify('distinct workload sizes', easy.name !== hard.name);
        const timed = ({ name }: typeof easy) => ({ name, samples: results.get(name).latency.samples ?? [] });
        separate({ easy: timed(easy), hard: timed(hard), minimumRatio });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Oracle };
