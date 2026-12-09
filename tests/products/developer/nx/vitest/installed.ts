import type { Workspace } from '@rasm/testing/nx/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installVitest = (workspace: Workspace) => workspace.install(import.meta.resolve('vitest/package.json'), import.meta.resolve('vite/package.json'), import.meta.resolve('@vitest/browser-playwright/package.json'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { installVitest };
