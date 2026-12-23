import { runCommands } from '#/executors/run/executor';
import { Launch } from '#/launch';

// --- [COMPOSITION] ---------------------------------------------------------------------

const launchCommands = runCommands.with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { launchCommands };
