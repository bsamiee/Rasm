import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

await import('@rasm/pdf/worker/runner.worker');
await navigator.locks.request('document worker', () => Effect.runPromise(Effect.never));
