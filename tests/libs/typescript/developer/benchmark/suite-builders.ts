import { Suite } from '@rasm/benchmark/suite';
import { Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const suiteOf = (benchmarks: readonly (Omit<(typeof Suite.Encoded)['benchmarks'][number], 'metrics'> & { readonly metrics: Record.ReadonlyRecord<string, Partial<(typeof Suite.Encoded)['benchmarks'][number]['metrics'][string]>> })[]): Suite =>
    Schema.decodeUnknownSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks: benchmarks.map((entry) => ({ ...entry, metrics: Record.map(entry.metrics, (series) => ({ samples: series.rounds?.flat(), ...series })) })) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { suiteOf };
