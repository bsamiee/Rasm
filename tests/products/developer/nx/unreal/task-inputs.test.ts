import plugin from '@rasm/nx-unreal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_FILES = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.js"] } }',
    'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
    'Engine2/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 7, "PatchVersion": 0 }\n',
    'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Description": "Game", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n',
    'Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3" }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal task hashes', () => {
    it.for([
        { project: 'Game', target: 'build', edited: { 'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 1 }\n' }, changes: true },
        { project: 'Marker', target: 'build', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine2", "Description": "Game", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: true },
        { project: 'Marker', target: 'build', edited: { 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Description": "Shooter", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n' }, changes: false },
        { project: 'Marker', target: 'build', edited: { 'Game/Plugins/Marker/marker.spec.js': 'export const ok = true;\n' }, changes: false },
        { project: 'Marker', target: 'build', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/Tools/stamp.py': 'VERSION = 2\n' }, changes: true },
        { project: 'Marker', target: 'build', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/marker.spec.js': 'export const ok = true;\n' }, changes: false },
        { project: 'Marker', target: 'build', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/Tools/tool.spec.js': 'export const ok = true;\n' }, changes: false },
        { project: 'Marker', target: 'test', edited: { 'Game/Source/Game/Game.cpp': '#include "Game.h"\n' }, changes: true },
    ])('$project:$target hash changes ($changes) after editing $edited', async ({ project, target, base = {}, edited, changes }, { workspace }) => {
        const before = await workspace.hashed({ graph: await workspace.write({ ...BASE_FILES, ...base }).graph(plugin), project, target });
        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(plugin), project, target });

        expect(before === after).toBe(!changes);
    });
});
