import { Suite } from '@rasm/benchmark/suite';
import { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSuite = Schema.decodeSync(Suite);
const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks'], host: Partial<Suite['host']> = {}): Suite => decodeSuite({ ecosystem: 'cpp', suite: 'unit', host: { platform: 'linux', arch: 'x64', ...host }, benchmarks });

// --- [EXPORTS] -------------------------------------------------------------------------

export { suiteOf };
