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
            'tsconfig.base.json': '{"compilerOptions":{"strict":true}}',
            'libs/shared/units.ts': 'export {};',
            'libs/other/tsconfig.json': '{"files":[],"compilerOptions":{"composite":true}}',
            'libs/lib/package.json': '{"name":"lib","version":"1.0.0"}',
            'libs/lib/tsconfig.json': '{"extends":"../../tsconfig.base.json","files":[],"references":[{"path":"./tsconfig.lib.json"},{"path":"../other"}]}',
            'libs/lib/tsconfig.lib.json': '{"include":["src/**/*.ts","../shared/*.ts"],"compilerOptions":{"composite":true,"rootDir":"..","outDir":"../../dist/lib","declarationDir":"types"}}',
            'libs/lib/src/nested/index.ts': 'export {};',
        })
        .graph(plugin, { outputPath: '.artifacts/npm/{projectName}' });

    expect([graph.nodes['lib']?.data.targets?.['build']?.inputs?.includes('{workspaceRoot}/libs/shared/*.ts'), 'pack' in (graph.nodes['lib']?.data.targets ?? {}), Workspace.unportable(graph)]).toStrictEqual([true, true, []]);
});
