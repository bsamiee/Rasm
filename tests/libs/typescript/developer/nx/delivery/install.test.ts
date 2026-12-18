import { chmodSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('install helper', () => {
    it('stages new files and atomically swaps existing destinations while preserving permissions', async ({ workspace }) => {
        workspace.write({ 'src/new.txt': 'fresh', 'src/tool.sh': '#!/bin/sh\necho v2\n', 'dest/tool.sh': '#!/bin/sh\necho v1\n' });
        chmodSync(join(workspace.root, 'src/tool.sh'), 0o755);

        await Runtime(
            install([
                [join(workspace.root, 'src/new.txt'), join(workspace.root, 'dest/new.txt')],
                [join(workspace.root, 'src/tool.sh'), join(workspace.root, 'dest/tool.sh')],
            ]),
        );

        expect([readFileSync(join(workspace.root, 'dest/new.txt'), 'utf-8'), readFileSync(join(workspace.root, 'dest/tool.sh'), 'utf-8'), statSync(join(workspace.root, 'dest/tool.sh')).mode & 0o777]).toStrictEqual(['fresh', '#!/bin/sh\necho v2\n', 0o755]);
    });
});
