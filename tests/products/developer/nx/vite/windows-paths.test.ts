import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [MODELS] --------------------------------------------------------------------------

const Planned = Schema.Array(Schema.Struct({ command: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({
        'package.json': '{"name":"repo","type":"module","workspaces":["apps/*"]}',
        'package-lock.json': '{}',
        'tsconfig.base.json': '{}',
        'tsconfig.shared.json': '{"extends":"./tsconfig.base.json"}',
        'tools/vite/base.ts': "export const outDir = '../../dist/web';\n",
        'apps/web/package.json': '{"name":"web","type":"module"}',
        'apps/web/tsconfig.json': '{"extends":"../../tsconfig.shared.json"}',
        'apps/web/index.html': '<!doctype html>\n',
        'apps/web/vite.config.ts': "import { outDir } from '../../tools/vite/base.ts';\n\nexport default { build: { outDir } };\n",
    });
});

describe('@rasm/nx-vite under Windows path separators', () => {
    it.for([
        { case: 'outDir config states', options: {} },
        { case: 'outputPath', options: { outputPath: '.artifacts/vite/{projectName}' } },
    ])('hands Nx and vite posix paths for a build into $case', async ({ options }, { workspace }) => {
        const graph = await workspace.graph(plugin, options);
        const planned = Schema.decodeSync(Planned)([graph.nodes['web']?.data.targets?.['build--vite']?.options, graph.nodes['web']?.data.targets?.['preview']?.options]);

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(planned.filter(({ command }) => command.includes('\\'))).toStrictEqual([]);
    });
});
