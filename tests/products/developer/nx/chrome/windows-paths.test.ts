import chrome from '@rasm/nx-chrome';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps forward slashes in the roots, inputs, outputs, and folders of nested extensions', async ({ workspace }) => {
    const graph = await workspace.write({ 'apps/chrome/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph(chrome, { outputPath: '.artifacts/{projectName}' });

    expect(graph.nodes).toHaveProperty(['clipper', 'data', 'root'], 'apps/chrome/clipper');
    expect(Workspace.unportable(graph)).toStrictEqual([]);
});
