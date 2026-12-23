import { Launch } from '@rasm/nx/launch';
import { run } from '#/executors/run/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runTests = run.with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
