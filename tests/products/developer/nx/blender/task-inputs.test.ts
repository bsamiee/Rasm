import { execFileSync } from 'node:child_process';
import { appendFileSync } from 'node:fs';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const LOCKED_PACKAGE = '\n[[package]]\nname = "numpy"\nversion = "2.4.0"\nsource = { registry = "https://pypi.org/simple" }\n';

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { target: 'pack', edited: 'apps/marker/panel.py', kept: 'apps/other.py', added: 'VALUE += 1\n' },
    { target: 'pack', edited: 'apps/marker/panel.spec.py', kept: 'apps/other.py', added: 'VALUE += 1\n' },
    { target: 'pack', edited: 'environment/uv.lock', kept: 'other/uv.lock', added: LOCKED_PACKAGE },
    { target: 'check', edited: 'apps/marker/blender_manifest.toml', kept: 'environment/uv.lock', added: 'name = "Marker Tools"\n', keptContent: LOCKED_PACKAGE },
])('$target runs again after an edit to $edited and not after one to $kept', async ({ target, edited, kept, added, keptContent = added }, { workspace }) => {
    workspace.write({
        'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.py"] } }',
        'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*"]\n',
        'other/pyproject.toml': '[project]\nname = "other"\nversion = "0.1.0"\nrequires-python = "==3.13.*"\n',
        'apps/marker/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
        'apps/marker/pyproject.toml': '[project]\nname = "marker-tools"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n',
        ...Object.fromEntries(['marker/panel.py', 'marker/panel.spec.py', 'other.py'].map((file) => [join('apps', file), 'VALUE = 1\n'])),
    });
    ['environment', 'other'].forEach((folder) => {
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
    });
    const hashed = async () => workspace.hashed({ graph: await workspace.graph(blender), project: 'marker-tools', target });
    const before = await hashed();

    appendFileSync(join(workspace.root, kept), keptContent);
    const afterKept = await hashed();
    appendFileSync(join(workspace.root, edited), added);
    const afterEdited = await hashed();

    expect(afterKept).toBe(before);
    expect(afterEdited).not.toBe(before);
});
