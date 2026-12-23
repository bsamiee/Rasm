import { execFileSync } from 'node:child_process';
import { join } from 'node:path/posix';
import blender from '@rasm/nx-blender';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [TESTS] ---------------------------------------------------------------------------

it('states workspace-relative posix paths for an extension, its probe, and its mirrored suite', async ({ workspace }) => {
    workspace.write({
        'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*", "../tests/apps/*", "../tests/probe"]\n',
        'apps/marker/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
        'apps/marker/pyproject.toml': '[project]\nname = "marker-tools"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n',
        'tests/apps/marker/pyproject.toml': '[project]\nname = "marker-suite"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n',
        'tests/apps/marker/test_panel.py': 'def test_panel():\n    pass\n',
        'tests/apps/marker/bench_panel.py': 'def test_panel(benchmark):\n    pass\n',
        'tests/probe/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "probe"\nversion = "1.2.3"\n',
        'tests/probe/pyproject.toml': '[project]\nname = "probe"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n',
        'tests/probe/test_registration.py': 'def test_registration():\n    pass\n',
    });
    execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'environment') }));

    const graph = await workspace.graph(blender, { testSupport: 'support/session' });

    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ 'marker-tools': 'apps/marker', 'marker-suite': 'tests/apps/marker', probe: 'tests/probe' });
    expect(Workspace.unportable(graph)).toStrictEqual([]);
    expect(Record.keys(Record.filter(graph.nodes, ({ data }) => Formatter.formatJson(data.targets).includes(workspace.root)))).toStrictEqual([]);
});
