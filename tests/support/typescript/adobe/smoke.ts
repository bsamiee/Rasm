import { env } from 'node:process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSmoke = (): boolean => env['BENCH_SMOKE'] === '1' || env['BENCH_SMOKE'] === 'true';

// --- [EXPORTS] -------------------------------------------------------------------------

export { isSmoke };
