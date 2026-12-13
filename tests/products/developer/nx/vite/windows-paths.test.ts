import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Schema, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [MODELS] --------------------------------------------------------------------------

const Planned = Schema.Struct({ build: Schema.Struct({ commands: Schema.Array(Schema.Struct({ command: Schema.Array(Schema.String) })) }), preview: Schema.Struct({ command: Schema.String }) });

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
    it('hands Nx and vite posix paths for a build into outputPath', async ({ workspace }) => {
        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/vite/{projectName}' });
        const { build, preview } = Schema.decodeUnknownSync(Planned)({ build: graph.nodes['web']?.data.targets?.['build']?.options, preview: graph.nodes['web']?.data.targets?.['preview']?.options });

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect([...build.commands.flatMap(Struct.get('command')), preview.command].filter((word) => word.includes('\\'))).toStrictEqual([]);
    });
});
