import { Effect } from 'effect';
import type { TestProject } from 'vitest/node';
import { installedDialects } from '#/installed-dialects';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = async (project: TestProject) => {
    project.provide('dialects', await Effect.runPromise(installedDialects.probeAll));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
