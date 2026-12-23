import { Launch } from '@rasm/nx/launch';
import { runCmake } from '#/executors/cmake/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runTests = runCmake.with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
