import { runCommands } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing/nx/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const PlaywrightFixture = {
    install: (workspace: Workspace) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': '{"name":"repo","workspaces":["apps/*"]}', 'package-lock.json': '{}' }),
    run: (workspace: Workspace, task: Parameters<Workspace['run']>[0]) =>
        workspace
            .execute(runCommands, task)
            .then(() => ({ success: true }))
            .catch(() => ({ success: false })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaywrightFixture };
