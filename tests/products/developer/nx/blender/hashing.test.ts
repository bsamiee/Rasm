import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_FILES = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.py"] } }',
    'uv.lock': 'version = 1\n',
    'pyproject.toml': '[tool.uv.workspace]\nmembers = ["tools"]\n',
    'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
    'tools/pyproject.toml': '[project]\nname = "marker_tools"\nversion = "1.2.3"\n',
    'tools/main.py': 'VALUE = 1\n',
    'tools/main.spec.py': 'VALUE = 1\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender task hashing', () => {
    it.for([
        { case: 'source file edit', project: 'marker_tools', target: 'pack', base: {}, edited: { 'tools/main.py': 'VALUE = 2\n' }, changes: true },
        { case: 'excluded production file edit', project: 'marker_tools', target: 'pack', base: {}, edited: { 'tools/main.spec.py': 'VALUE = 2\n' }, changes: false },
        { case: 'root uv.lock edit', project: 'marker_tools', target: 'pack', base: {}, edited: { 'uv.lock': 'version = 2\n' }, changes: true },
        {
            case: 'glob-resolved external uv.lock edit',
            project: 'rasm-darkroom',
            target: 'pack',
            base: {
                'libs/python/blender/uv.lock': 'version = 1\n',
                'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*"]\n',
                'products/apps/blender/darkroom/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "darkroom"\nversion = "0.1.0"\n',
                'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
            },
            edited: { 'libs/python/blender/uv.lock': 'version = 2\n' },
            changes: true,
        },
        { case: 'check target reacts to uv.lock edit', project: 'marker_tools', target: 'check', base: {}, edited: { 'uv.lock': 'version = 2\n' }, changes: true },
    ])('$project:$target hash changes ($changes) on $case', async ({ project, target, base, edited, changes }, { workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: 'case "$*" in *" workspace "*) PATH="${PATH#*:}" exec uv "$@" ;; esac; echo 0f1e2d' });
        const before = await workspace.hashed({ graph: await workspace.write({ ...BASE_FILES, ...base }).graph(blender), project, target });
        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(blender), project, target });

        expect(before === after).toBe(!changes);
    });
});
