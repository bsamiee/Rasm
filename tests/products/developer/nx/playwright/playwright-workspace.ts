import { Workspace } from '@rasm/testing-nx/workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('installed', { auto: true }, ({ workspace }) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': '{ "name": "repo", "workspaces": ["apps/*"] }', 'package-lock.json': '{}' }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
