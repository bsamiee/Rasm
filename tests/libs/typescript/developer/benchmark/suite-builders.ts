import { Suite } from '@rasm/benchmark/suite';
import { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMeasurement = Schema.decodeSync(Suite.Measurement);
const suiteOf = (benchmarks: (typeof Suite.Measurement)['Encoded']['benchmarks'], host: Partial<Suite['host']> = {}): Suite => Suite.of(decodeMeasurement({ benchmarks, host }), { ecosystem: 'cpp', suite: 'unit', host: { platform: 'linux', arch: 'x64' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { suiteOf };
