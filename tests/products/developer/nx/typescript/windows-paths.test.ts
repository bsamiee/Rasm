import plugin from '@rasm/nx-typescript';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('inference under Windows path separators', () => {
    it('hands Nx posix roots, inputs, outputs, and working folders', async ({ workspace }) => {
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

        expect([graph.nodes['lib']?.data.targets?.['build']?.inputs?.includes('{workspaceRoot}/libs/shared/units.ts'), 'pack' in (graph.nodes['lib']?.data.targets ?? {}), Workspace.unportable(graph)]).toStrictEqual([true, true, []]);
    });
});
