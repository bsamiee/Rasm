import { Launch } from '@rasm/nx/launch';
import { runCargo } from '#/executors/cargo/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runTests = runCargo.with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
