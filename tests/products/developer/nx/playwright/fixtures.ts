import type { Workspace } from '@rasm/testing/nx/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installPlaywright = (workspace: Workspace) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': '{"name":"repo","workspaces":["apps/*"]}', 'package-lock.json': '{}' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { installPlaywright };
