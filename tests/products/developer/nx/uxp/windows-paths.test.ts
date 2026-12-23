import uxp from '@rasm/nx-uxp';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps forward slashes in the roots, inputs, outputs, and folders of nested plugins', async ({ workspace }) => {
    const graph = await workspace.write({ 'apps/adobe/indesign/panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "0.1.0", "host": { "app": "ID", "minVersion": "20.0.0" } }' }).graph(uxp, { outputPath: '.artifacts/uxp/{projectName}' });

    expect(graph.nodes).toHaveProperty(['com.example.panel', 'data', 'root'], 'apps/adobe/indesign/panel');
    expect(Workspace.unportable(graph)).toStrictEqual([]);
});
