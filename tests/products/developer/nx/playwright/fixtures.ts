import type { Workspace } from '@rasm/testing-nx/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const PlaywrightFixture = {
    install: (workspace: Workspace) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': '{"name":"repo","workspaces":["apps/*"]}', 'package-lock.json': '{}' }),
    run: (workspace: Workspace, task: Parameters<Workspace['run']>[0]) => workspace.run(task).catch(() => ({ success: false })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaywrightFixture };
