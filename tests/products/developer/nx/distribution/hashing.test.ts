import { join } from 'node:path';
import { createNodes } from '@rasm/nx-distribution';
import { it, shimmed } from '@rasm/testing/nx';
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
            project: 'marker',
            target: 'build',
            base: {
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["rhino"] }',
                'rhino/manifest.yml': 'name: marker\nversion: 1.2.3\nauthors: [Suite]\ndescription: Marks points\n',
                'rhino/package.json': '{ "name": "marker", "nx": { "targets": { "build--yak": { "inputs": ["default", "{workspaceRoot}/docs/notes.md"] } } } }',
            },
            edited: { 'docs/notes.md': 'Other notes\n' },
            changes: true,
        },
        { project: 'Game', target: 'build--unreal', edited: { 'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 1 }\n' }, changes: true },
        { project: 'Marker', target: 'build--unreal', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine2", "Description": "Game", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: true },
        { project: 'Marker', target: 'build--unreal', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Description": "Shooter", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: false },
        { project: 'Marker', target: 'test--unreal', edited: { 'Game/Source/Game/Game.cpp': '#include "Game.h"\n' }, changes: true },
    ])('$project:$target hash changes ($changes) after editing $edited', async ({ project, target, base = {}, edited, changes }, { workspace }) => {
        shimmed(join(workspace.root, '.bin'), { uv: 'echo 0f1e2d' });
        shimmed(join(workspace.root, 'sdk', 'x86_64-unknown-linux-gnu', 'bin'), { clang: 'echo clang version 1' });
        vi.stubEnv('LINUX_MULTIARCH_ROOT', join(workspace.root, 'sdk'));
        const before = await workspace.hashed(await workspace.write({ ...files, ...base }).graph({ createNodes }), project, target);

        const after = await workspace.hashed(await workspace.write(edited).graph({ createNodes }), project, target);

        expect(before === after).toBe(!changes);
    });
});
