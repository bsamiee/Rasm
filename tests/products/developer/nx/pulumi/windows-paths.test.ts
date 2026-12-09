import { readFileSync } from 'node:fs';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const NESTED = {
    'package.json': '{"name":"root","workspaces":["stacks/*/*","sites/*"]}',
    'stacks/cloud/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './bin/stacks.mjs', dependencies: { '@pulumi/pulumi': '*' }, nx: { metadata: { pulumi: { hosts: { config: 'hosting.config.ts' } } } } }),
    'stacks/cloud/infra/bin/stacks.mjs': "import { writeFileSync } from 'node:fs';\nwriteFileSync(new URL('ran.txt', import.meta.url), process.argv.slice(2).join(' '));\n",
    'sites/web/package.json': '{"name":"web"}',
    'sites/web/hosting.config.ts': 'export default {};\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Windows path separators', () => {
    it('hands Nx workspace-relative posix roots, inputs, and working folders', async ({ workspace }) => {
        const graph = await workspace.write(NESTED).graph(pulumi);

        expect(Workspace.unportable(graph)).toStrictEqual([]);
    });

    it('runs a program in a parent-relative folder from a package it hosts', async ({ workspace }) => {
        const graph = await workspace.write(NESTED).graph(pulumi);

        const { success } = await workspace.run({ graph, project: 'web', target: 'deploy' });

        expect(success).toBe(true);
        expect(readFileSync(`${workspace.root}/stacks/cloud/infra/bin/ran.txt`, 'utf-8')).toBe('deploy');
    });
});
