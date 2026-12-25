import { homedir } from 'node:os';
import process from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { shareTools } from '@rasm/testing-nx/share-tools';
import { Struct } from 'effect';
import type { TestProject } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly inferences: { readonly data: string; readonly variables: NodeJS.ProcessEnv };
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = (project: TestProject) => {
    project.provide('inferences', { data: NxWorkspace.dataDirectory(workspaceRoot), variables: { HOME: homedir(), ...Struct.pick(process.env, ['CACHE_DIR', 'NX_PARALLEL']) } });
    return shareTools()(project);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
