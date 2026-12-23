import plugin from '@rasm/nx-typescript';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps forward slashes in the roots, inputs, outputs, and working folders Nx receives', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('knip')).href)
        .write({
            'package.json': '{"name":"root","workspaces":["libs/*"]}',
            'package-lock.json': '',
            'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }',
            'tsconfig.node.json': '{ "extends": "./shared/tsconfig.base.json", "include": ["**/*.ts"] }',
            'shared/tsconfig.base.json': '{ "compilerOptions": { "composite": true } }',
            'libs/lib/package.json': '{"name":"lib","version":"1.0.0"}',
            'libs/lib/concept/index.ts': 'export {};',
        })
        .graph(plugin, { outputPath: '.artifacts/npm/{projectName}' });

    const { build, pack } = graph.nodes['lib']?.data.targets ?? {};

    expect([build?.inputs, Workspace.outputs({ graph, project: 'lib', target: 'build' }), pack?.outputs, Workspace.unportable(graph)]).toStrictEqual([
        expect.arrayContaining([expect.objectContaining({ json: '{workspaceRoot}/shared/tsconfig.base.json' })]),
        ['libs/lib/dist'],
        ['{workspaceRoot}/.artifacts/npm/lib/lib.tgz'],
        [],
    ]);
});
