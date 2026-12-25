import { execFileSync } from 'node:child_process';
import { appendFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const LOCKED_PACKAGE = '\n[[package]]\nname = "numpy"\nversion = "2.4.0"\nsource = { registry = "https://pypi.org/simple" }\n';

const it = Workspace.it.extend('extension', { scope: 'file' }, async ({ fileWorkspace }) => {
    fileWorkspace.write({
        'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.py"] } }',
        'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*"]\n',
        'other/pyproject.toml': '[project]\nname = "other"\nversion = "0.1.0"\nrequires-python = "==3.13.*"\n',
        'apps/marker/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
        'apps/marker/pyproject.toml': '[project]\nname = "marker-tools"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n',
        ...Object.fromEntries(['marker/panel.py', 'marker/panel.spec.py', 'other.py'].map((file) => [join('apps', file), 'VALUE = 1\n'])),
    });
    ['environment', 'other'].forEach((folder) => {
        execFileSync(...fileWorkspace.spawned('uv', ['lock', '--quiet'], { cwd: join(fileWorkspace.root, folder) }));
    });
    const hashes = async () => {
        const graph = await fileWorkspace.graph(blender);
        const [pack, check] = await Promise.all(['pack', 'check'].map((target) => fileWorkspace.hashed({ graph, project: 'marker-tools', target })));
        return { pack, check };
    };
    return { workspace: fileWorkspace, hashes, before: await hashes() };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { edited: 'apps/marker/panel.py', added: 'VALUE += 1\n', apart: { pack: true, check: true } },
    { edited: 'apps/marker/panel.spec.py', added: 'VALUE += 1\n', apart: { pack: true, check: false } },
    { edited: 'apps/marker/blender_manifest.toml', added: 'name = "Marker Tools"\n', apart: { pack: true, check: true } },
    { edited: 'apps/other.py', added: 'VALUE += 1\n', apart: { pack: false, check: false } },
    { edited: 'environment/uv.lock', added: LOCKED_PACKAGE, apart: { pack: true, check: false } },
    { edited: 'other/uv.lock', added: LOCKED_PACKAGE, apart: { pack: false, check: false } },
])('runs again after an edit to $edited: $apart', async ({ edited, added, apart }, { extension: { workspace, hashes, before } }) => {
    const file = join(workspace.root, edited);
    const original = readFileSync(file);

    appendFileSync(file, added);
    const after = await hashes();
    workspace.write({ [edited]: original });

    expect({ pack: after.pack !== before.pack, check: after.check !== before.check }).toStrictEqual(apart);
});
