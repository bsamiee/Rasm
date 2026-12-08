import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { runCommands } from '@rasm/nx/executors/run';
import { it } from '@rasm/testing/nx';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('temporary', { auto: true }, ({ workspace }) => {
        const folder = join(workspace.root, 'tmp', 'temporary');
        mkdirSync(folder, { recursive: true });
        vi.stubEnv('TMPDIR', folder);
        return folder;
    })
    .extend(
        'check',
        ({ workspace }) =>
            (task: Parameters<typeof workspace.run>[0]) =>
                workspace
                    .execute(runCommands, task)
                    .then(() => true)
                    .catch(() => false),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
