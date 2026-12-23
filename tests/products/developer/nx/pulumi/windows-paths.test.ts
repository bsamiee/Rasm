import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

const NESTED = {
    'package.json': '{"name":"root","workspaces":["stacks/*/*","sites/*"]}',
    'stacks/cloud/infra/Pulumi.json': '{"name":"infra","runtime":"nodejs"}',
    'stacks/cloud/infra/package.json': Formatter.formatJson({ name: 'infra', main: './bin/stacks.mjs', nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
    'stacks/cloud/infra/bin/stacks.mjs': 'export {};\n',
    'sites/web/package.json': '{"name":"web"}',
    'sites/web/hosting.config.ts': 'export default {};\n',
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Windows path separators', () => {
    it('hands Nx workspace-relative posix roots, inputs, and options, those of a package a program in another folder hosts included', async ({ workspace }) => {
        const graph = await workspace.write(NESTED).graph(pulumi);

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(graph.nodes['web']?.data.targets?.['deploy']?.options).toStrictEqual({ cwd: 'stacks/cloud/infra', app: { config: 'sites/web/hosting.config.ts', build: 'build' }, scope: 'cloud' });
    });
});
