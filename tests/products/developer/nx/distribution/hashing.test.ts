import { join } from 'node:path';
import { createNodes } from '@rasm/nx-distribution';
import { it, prependPath } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const files = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.js"] } }',
    'docs/notes.md': 'Notes\n',
    'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }',
    'panel/main.js': 'export const main = 1;\n',
    'panel/main.spec.js': 'main;\n',
    'uv.lock': 'version = 1\n',
    'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
    'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
    'Engine2/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 7, "PatchVersion": 0 }\n',
    'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Description": "Game", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n',
    'Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3" }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task hashes', () => {
    it.for([
        { project: 'com.example.panel', target: 'build--uxp', edited: { 'panel/main.js': 'export const main = 2;\n' }, changes: true },
        { project: 'com.example.panel', target: 'build--uxp', edited: { 'panel/main.spec.js': 'main();\n' }, changes: false },
        { project: 'com.example.panel', target: 'build--uxp', base: { 'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }' }, edited: { 'panel/main.spec.js': 'main();\n' }, changes: true },
        { project: 'marker_tools', target: 'build--blender', edited: { 'uv.lock': 'version = 2\n' }, changes: true },
        {
            project: 'marker-tests',
            target: 'build--blender',
            base: { 'tests/tools/blender_manifest.toml': files['tools/blender_manifest.toml'], 'tests/tools/pyproject.toml': '[project]\nname = "marker-tests"\n[tool.rasm.blender]\nmanifest = "blender_manifest.toml"\nworkspace = "../../lib"\nmodes = ["case"]\n', 'lib/uv.lock': 'version = 1\n' },
            edited: { 'lib/uv.lock': 'version = 2\n' },
            changes: true,
        },
        { project: 'Game', target: 'build--unreal', edited: { 'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 1 }\n' }, changes: true },
        { project: 'Marker', target: 'build--unreal', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine2", "Description": "Game", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: true },
        { project: 'Marker', target: 'build--unreal', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Description": "Shooter", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: false },
        { project: 'Marker', target: 'build--unreal', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/Tools/stamp.py': 'VERSION = 2\n' }, changes: true },
        { project: 'Marker', target: 'pack--unreal', base: { 'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/Extras/**/*"] } }' }, edited: { 'Game/Plugins/Marker/Extras/notes.md': 'Notes\n' }, changes: true },
        { project: 'Marker', target: 'test--unreal', edited: { 'Game/Source/Game/Game.cpp': '#include "Game.h"\n' }, changes: true },
    ])('$project:$target hash changes ($changes) after editing $edited', async ({ project, target, base = {}, edited, changes }, { workspace }) => {
        prependPath(join(workspace.root, '.bin'), { uv: 'echo 0f1e2d' });
        prependPath(join(workspace.root, 'sdk', 'x86_64-unknown-linux-gnu', 'bin'), { clang: 'echo clang version 1' });
        vi.stubEnv('LINUX_MULTIARCH_ROOT', join(workspace.root, 'sdk'));
        const before = await workspace.hashed(await workspace.write({ ...files, ...base }).graph({ createNodes }), project, target);

        const after = await workspace.hashed(await workspace.write(edited).graph({ createNodes }), project, target);

        expect(before === after).toBe(!changes);
    });

    it('hashes the version header of a native SDK and never the folder holding it', async ({ workspace }) => {
        const sdks = { 'older/Version.h': '9.1\n', 'copied/Version.h': '9.1\n', 'newer/Version.h': '9.2\n' };
        const graph = await workspace.write({ ...files, ...sdks, 'rhino/manifest.yml': 'name: marker\nversion: 1.2.3\nauthors: [Suite]\ndescription: Marks points\n' }).graph({ createNodes }, { nativeSdks: { yak: { FIXTURE_RHINO_SDK: 'Version.h' } } });
        const hashUnder = (sdk: string) => {
            vi.stubEnv('FIXTURE_RHINO_SDK', join(workspace.root, sdk));
            return workspace.hashed(graph, 'marker', 'build--yak');
        };
        const [unset, older, copied, newer] = [await workspace.hashed(graph, 'marker', 'build--yak'), await hashUnder('older'), await hashUnder('copied'), await hashUnder('newer')];

        expect(copied).toBe(older);
        expect(new Set([unset, older, newer]).size).toBe(3);
    });
});
