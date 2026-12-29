import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const install = (workspace: Workspace, ...members: readonly string[]) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': Formatter.formatJson({ name: 'repo', workspaces: ['apps/*', ...members] }), 'package-lock.json': '{}' });
const test = Workspace.it.extend('installed', { auto: true }, ({ workspace }) => install(workspace));

// --- [EXPORTS] -------------------------------------------------------------------------

export { install, test };
