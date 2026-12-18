import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('keeps forward slashes in the paths Nx and vite receive for a build into an outputPath', async ({ workspace }) => {
    const graph = await workspace
        .install(import.meta.resolve('vite/package.json'))
        .write({
            'package.json': '{ "name": "repo", "type": "module", "workspaces": ["apps/*"] }',
            'package-lock.json': '{}',
            'apps/web/package.json': '{ "name": "web", "type": "module" }',
            'apps/web/index.html': '<!doctype html>\n',
            'apps/web/vite.config.ts': "export default { build: { outDir: '../../dist/web' } };\n",
        })
        .graph(plugin, { outputPath: '.artifacts/vite/{projectName}' });

    const commands = Schema.decodeUnknownSync(Schema.Record(Schema.Literals(['build', 'preview']), Schema.Struct({ options: Schema.Struct({ command: Schema.String }) })))(graph.nodes['web']?.data.targets, { onExcessProperty: 'ignore' });

    expect([Workspace.unportable(graph), Object.values(commands).filter(({ options }) => options.command.includes('\\'))]).toStrictEqual([[], []]);
});
