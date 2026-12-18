import { Effect } from 'effect';
import type { TestProject } from 'vitest/node';
import { Dialects } from '#/installed-dialects';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = async (project: TestProject) => {
    project.provide('dialects', await Effect.runPromise(Dialects.probe));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
