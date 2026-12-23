import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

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

    const { build, preview } = graph.nodes['web']?.data.targets ?? {};

    expect(Workspace.unportable(graph)).toStrictEqual([]);
    expect(Formatter.formatJson([build, preview])).not.toContain(String.raw`\\`);
});
