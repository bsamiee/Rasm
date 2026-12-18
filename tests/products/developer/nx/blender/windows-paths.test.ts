import blender from '@rasm/nx-blender';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = {
    'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
    'libs/python/blender/uv.lock': [
        'version = 1',
        '[manifest]',
        'members = ["rasm-darkroom", "rasm-darkroom-tests", "rasm-extension-tests"]',
        '[[package]]\nname = "rasm-darkroom"\nsource = { virtual = "../../../products/apps/blender/darkroom" }',
        '[[package]]\nname = "rasm-darkroom-tests"\nsource = { virtual = "../../../tests/products/apps/blender/darkroom" }',
        '[[package]]\nname = "rasm-extension-tests"\nsource = { virtual = "../../../tests/libs/python/blender/extension" }',
    ].join('\n'),
    'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/libs/python/blender/*", "../../../tests/products/apps/blender/*"]\n',
    'products/apps/blender/darkroom/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "darkroom"\nversion = "0.1.0"\n',
    'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
    'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
    'tests/products/apps/blender/darkroom/test_smoke.py': 'def test_smoke(): pass\n',
    'tests/products/apps/blender/darkroom/bench_smoke.py': 'def test_bench(benchmark): pass\n',
    'tests/libs/python/blender/extension/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "rasm_extension_tests"\nversion = "0.1.0"\n',
    'tests/libs/python/blender/extension/pyproject.toml': '[project]\nname = "rasm-extension-tests"\nversion = "0.1.0"\n',
    'tests/libs/python/blender/extension/test_basic.py': 'def test_smoke(): pass\n',
    'tests/libs/python/blender/extension/test_panel.py': 'def test_panel(): pass\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender under Windows path separators', () => {
    it('emits strictly workspace-relative POSIX paths across every root, input, output, and target option', async ({ workspace }) => {
        const graph = await workspace.write(FILES).graph(blender, { testSupport: 'tests/support/python/blender_host' });

        const leaking = Record.keys(
            Record.filter(
                Record.map(graph.nodes, ({ data }) => Formatter.formatJson(data.targets)),
                (serialized) => serialized.includes(workspace.root),
            ),
        );

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(leaking).toStrictEqual([]);
        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['rasm-darkroom', 'rasm-darkroom-tests', 'rasm-extension-tests']);
    });
});
