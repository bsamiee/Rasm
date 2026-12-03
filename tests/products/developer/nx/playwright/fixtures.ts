import { it as workspaced } from '@rasm/testing/nx';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('modules', { auto: true }, ({ workspace }) => {
    workspace.install(import.meta.resolve('@playwright/test/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","workspaces":["apps/*"]}', 'package-lock.json': '{}' });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
