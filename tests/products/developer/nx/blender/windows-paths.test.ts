import blender from '@rasm/nx-blender';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = {
    'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
    'libs/python/blender/uv.lock': 'version = 1\n',
    'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/libs/python/blender/*", "../../../tests/products/apps/blender/*"]\n',
    'products/apps/blender/darkroom/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "darkroom"\nversion = "0.1.0"\n',
    'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
    'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
    'tests/products/apps/blender/darkroom/case_smoke.py': 'def run(addon, out): pass\n',
    'tests/libs/python/blender/extension/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "rasm_extension_tests"\nversion = "0.1.0"\n',
    'tests/libs/python/blender/extension/pyproject.toml': '[project]\nname = "rasm-extension-tests"\nversion = "0.1.0"\n',
    'tests/libs/python/blender/extension/case_basic.py': 'def run(addon, out): pass\n',
    'tests/libs/python/blender/extension/ui_panel.py': 'def run(addon, out): yield 0.0\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender under Windows path separators', () => {
    it('emits strictly workspace-relative POSIX paths across every root, input, output, and target option', async ({ workspace }) => {
        const graph = await workspace.write(FILES).graph(blender, { testSupport: 'tests/support/blender' });

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['rasm-darkroom', 'rasm-darkroom-tests', 'rasm-extension-tests']);
    });

    it('leaks no host workspace root into any inferred target configuration', async ({ workspace }) => {
        const graph = await workspace.write(FILES).graph(blender, { testSupport: 'tests/support/blender' });

        const leaking = Record.keys(
            Record.filter(
                Record.map(graph.nodes, ({ data }) => Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(data.targets)),
                (serialized) => serialized.includes(workspace.root),
            ),
        );

        expect(leaking).toStrictEqual([]);
    });
});
