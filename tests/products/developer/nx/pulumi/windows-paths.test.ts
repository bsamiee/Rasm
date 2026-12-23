import { readFileSync } from 'node:fs';
import { runCommandsExecutor } from '@nx/devkit/internal';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const NESTED = {
    'package.json': '{"name":"root","workspaces":["stacks/*/*","sites/*"]}',
    'stacks/cloud/infra/Pulumi.json': '{"name":"infra","runtime":"nodejs"}',
    'stacks/cloud/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './bin/stacks.mjs', nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
    'stacks/cloud/infra/bin/stacks.mjs': "import { writeFileSync } from 'node:fs';\nwriteFileSync(new URL('ran.txt', import.meta.url), process.argv.slice(2).join(' '));\n",
    'sites/web/package.json': '{"name":"web"}',
    'sites/web/hosting.config.ts': 'export default {};\n',
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Windows path separators', () => {
    it('hands Nx workspace-relative posix roots, inputs, and working folders, and runs a program in a parent-relative folder from a package it hosts', async ({ workspace }) => {
        const graph = await workspace.write(NESTED).graph(pulumi);

        const { success } = await workspace.execute(runCommandsExecutor, { graph, project: 'web', target: 'deploy' });

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(success).toBe(true);
        expect(readFileSync(`${workspace.root}/stacks/cloud/infra/bin/ran.txt`, 'utf-8')).toBe('deploy --app-config=hosting.config.ts');
    });
});
