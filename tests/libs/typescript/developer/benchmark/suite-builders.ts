import { Suite } from '@rasm/benchmark/suite';
import { type Array, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSuite = Schema.decodeUnknownSync(Suite);
const suiteOf = (
    benchmarks: readonly (Omit<(typeof Suite.Encoded)['benchmarks'][number], 'metrics'> & {
        readonly metrics: Record.ReadonlyRecord<string, Omit<(typeof Suite.Encoded)['benchmarks'][number]['metrics'][string], 'samples'> & ({ readonly samples: Array.NonEmptyReadonlyArray<number> } | { readonly rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>> })>;
    })[],
    host?: Suite['host'],
): Suite => decodeSuite({ ecosystem: 'cpp', suite: 'unit', ...(host !== undefined && { host }), benchmarks: benchmarks.map((entry) => ({ ...entry, metrics: Record.map(entry.metrics, (series) => ('samples' in series ? series : { ...series, samples: series.rounds.flat() })) })) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { suiteOf };
