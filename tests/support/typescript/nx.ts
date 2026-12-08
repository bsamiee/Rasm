import { mkdtempDisposableSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'vitest';
import { Workspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('workspace', ({ onTestFinished }) => Workspace.enter(onTestFinished))
    .extend('fileWorkspace', { scope: 'file' }, ({}, { onCleanup }) => Workspace.enter(onCleanup, true))
    .extend('scratch', ({}, { onCleanup }) => {
        const made = new DisposableStack();
        onCleanup(() => made.dispose());
        return (prefix: string) => made.use(mkdtempDisposableSync(join(realpathSync(tmpdir()), prefix))).path;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
