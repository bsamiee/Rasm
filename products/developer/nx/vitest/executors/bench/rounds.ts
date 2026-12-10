import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Record, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mergeRounds = Effect.fnUntraced(function* (rounds: readonly Suite[], ecosystem: string, suite: string) {
    const grouped = Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'));
    const findings = [
        ...rounds.flatMap(({ benchmarks }, round) => (Array.isReadonlyArrayEmpty(benchmarks) || Array.dedupe(benchmarks.map(Struct.get('name'))).length !== benchmarks.length ? [`round ${round + 1}: missing or duplicate benchmark results`] : [])),
        ...Record.collect(grouped, (name, entries) => {
            const first = Array.headNonEmpty(entries);
            return entries.length !== rounds.length ||
                entries.some(
                    ({ metrics, digest }) =>
                        digest !== first.digest ||
                        !Array.isReadonlyArrayEmpty(Array.difference(Record.keys(metrics), Record.keys(first.metrics))) ||
                        Record.toEntries(first.metrics).some(([metric, series]) => {
                            const actual = metrics[metric];
                            return actual === undefined || series.unit !== actual.unit || series.budget !== actual.budget || series.polarity !== actual.polarity;
                        }),
                )
                ? [`${name}: benchmark coverage, digest or metric metadata changed between rounds`]
                : [];
        }).flat(),
    ];
    yield* Effect.forEach(findings, (detail) => NxError.of({ _tag: 'Refused', detail }, suite), { discard: true });
    const benchmarks = Record.values(grouped).map((entries) => {
        const first = Array.headNonEmpty(entries);
        return {
            ...first,
            metrics: Record.map(first.metrics, (series, metric) => {
                const seriesRounds = Array.appendAll(
                    [series.samples],
                    entries.slice(1).flatMap((entry) => Array.fromNullishOr(entry.metrics[metric]?.samples)),
                );
                return { ...series, samples: Array.appendAll(series.samples, seriesRounds.slice(1).flat()), rounds: seriesRounds };
            }),
        };
    });
    return new Suite({ ecosystem, suite, host: rounds[0]?.host ?? { platform, arch }, benchmarks });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mergeRounds };
