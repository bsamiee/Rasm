import { Effect } from 'effect';
import type { TestProject } from 'vitest/node';
import { InstalledDialects } from '#/installed-dialects';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = async (project: TestProject) => {
    project.provide('dialects', await Effect.runPromise(InstalledDialects.probeAll));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
