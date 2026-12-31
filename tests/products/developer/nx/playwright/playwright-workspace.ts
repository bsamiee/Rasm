import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const install = (workspace: Workspace, members: readonly string[]) => workspace.install(import.meta.resolve('@playwright/test/package.json')).write({ 'package.json': Formatter.formatJson({ name: 'repo', workspaces: ['apps/*', ...members] }), 'package-lock.json': '{}' });

const test = Workspace.it
    .extend('members', { scope: 'file' }, Array.empty<string>())
    .extend('workspace', ({ workspace, members }) => install(workspace, members))
    .extend('fileInstalled', { scope: 'file' }, ({ fileWorkspace, members }) => install(fileWorkspace, members));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
