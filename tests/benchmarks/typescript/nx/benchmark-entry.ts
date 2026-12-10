import type { Suite } from '@rasm/nx/benchmark/suite';

// --- [TYPES] ---------------------------------------------------------------------------

type BenchmarkEntry = (typeof Suite.Encoded)['benchmarks'][number];

// --- [EXPORTS] -------------------------------------------------------------------------

export type { BenchmarkEntry };
