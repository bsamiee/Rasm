import blender from '@rasm/nx-blender';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

const { it } = Workspace;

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

const darkroomLock = (version: number) => `version = ${version}\n[manifest]\nmembers = ["rasm-darkroom"]\n[[package]]\nname = "rasm-darkroom"\nsource = { virtual = "../../../products/apps/blender/darkroom" }\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender task hashing', () => {
    it.for([
        { case: 'source file edit', project: 'marker_tools', target: 'pack', base: {}, edited: { 'tools/main.py': 'VALUE = 2\n' }, changes: true },
        { case: 'excluded production file edit', project: 'marker_tools', target: 'pack', base: {}, edited: { 'tools/main.spec.py': 'VALUE = 2\n' }, changes: false },
        {
            case: 'glob-resolved external uv.lock edit',
            project: 'rasm-darkroom',
            target: 'pack',
            base: {
                'libs/python/blender/uv.lock': darkroomLock(1),
                'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*"]\n',
                'products/apps/blender/darkroom/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "darkroom"\nversion = "0.1.0"\n',
                'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
            },
            edited: { 'libs/python/blender/uv.lock': darkroomLock(2) },
            changes: true,
        },
        { case: 'check target ignores unrelated uv.lock edit', project: 'marker_tools', target: 'check', base: {}, edited: { 'uv.lock': 'version = 2\n' }, changes: false },
        { case: 'check target reacts to blender_manifest.toml edit', project: 'marker_tools', target: 'check', base: {}, edited: { 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.4"\n' }, changes: true },
    ])('$project:$target hash changes ($changes) on $case', async ({ project, target, base, edited, changes }, { workspace }) => {
        const before = await workspace.hashed({ graph: await workspace.write({ ...BASE_FILES, ...base }).graph(blender), project, target });
        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(blender), project, target });

        expect(before === after).toBe(!changes);
    });
});
