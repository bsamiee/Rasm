import { Launch } from '@rasm/nx/launch';
import { unreal } from '#/executors/unreal/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runTests = unreal.with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
