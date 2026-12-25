import { join } from 'node:path';
import { execPath } from 'node:process';
import { FsTree } from '@nx/devkit/internal';
import { updateLocks } from '@rasm/nx/release/update-locks';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { case: 'a release', options: { dryRun: false }, changed: ['a/tool.lock'], lock: 'v2' },
    { case: 'a dry run', options: { dryRun: true }, changed: [], lock: 'v1' },
    { case: 'a release skipping lockfiles', options: { dryRun: false, rootVersionActionsOptions: { skipLockFileUpdate: true } }, changed: [], lock: 'v1' },
])('reports $changed after $case', async ({ options, changed, lock }, { workspace }) => {
    workspace.write({ 'nx.json': '{}', 'a/tool.lock': 'v1', 'b/tool.lock': 'v2', 'lock.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync('tool.lock', 'v2');\n" });

    const updated = await updateLocks('tool.lock', [execPath, join(workspace.root, 'lock.mjs')])(workspace.root, options);

    expect([updated, new FsTree(workspace.root, false).read('a/tool.lock', 'utf-8')]).toStrictEqual([{ changedFiles: changed, deletedFiles: [] }, lock]);
});
