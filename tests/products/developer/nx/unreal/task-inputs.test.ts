import plugin from '@rasm/nx-unreal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const }));

const { it } = Workspace;

const ENGINE = { MajorVersion: 5, MinorVersion: 6, PatchVersion: 0 };
const GAME = { FileVersion: 3, EngineAssociation: '../Engine', Description: 'Game', Plugins: [{ Name: 'Marker', Enabled: true }] };
const BASE_FILES = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.js"] } }',
    'Engine/Engine/Build/Build.version': Formatter.formatJson(ENGINE),
    'Engine2/Engine/Build/Build.version': Formatter.formatJson({ ...ENGINE, MinorVersion: 7 }),
    'Game/Game.uproject': Formatter.formatJson(GAME),
    'Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3", "nx": { "packages": { "Source/ThirdParty/Native": { "root": "libs/native" } } } }\n',
    'libs/CMakePresets.json': '{ "version": 10, "configurePresets": [{ "name": "unreal", "toolchainFile": "${sourceDir}/toolchains/unreal.cmake" }] }',
    'libs/toolchains/unreal.cmake': 'set(CMAKE_CXX_STANDARD 20)\n',
    'libs/native/project.json': '{ "name": "native_lib", "targets": { "build": { "command": "true", "cache": true } } }',
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/nx-unreal task hashes', () => {
    it.for([
        { project: 'Game', edited: { 'Engine/Engine/Build/Build.version': Formatter.formatJson({ ...ENGINE, PatchVersion: 1 }) }, changes: true },
        { project: 'Marker', edited: { 'Game/Game.uproject': Formatter.formatJson({ ...GAME, EngineAssociation: '../Engine2' }) }, changes: true },
        { project: 'Marker', edited: { 'Game/Game.uproject': Formatter.formatJson({ ...GAME, Description: 'Shooter' }) }, changes: false },
        { project: 'Marker', edited: { 'Game/Plugins/Marker/marker.spec.js': 'export const ok = true;\n' }, changes: false },
        { project: 'Marker', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/Tools/stamp.py': 'VERSION = 2\n' }, changes: true },
        { project: 'Marker', base: { 'Game/Plugins/Marker/Tools/project.json': '{ "name": "tools" }' }, edited: { 'Game/Plugins/Marker/Tools/tool.spec.js': 'export const ok = true;\n' }, changes: false },
        { project: 'native_lib', target: 'install--unreal-5.6', edited: { 'Engine/Engine/Build/Build.version': Formatter.formatJson({ ...ENGINE, PatchVersion: 1 }) }, changes: true },
        { project: 'native_lib', target: 'install--unreal-5.6', edited: { 'libs/toolchains/unreal.cmake': 'set(CMAKE_CXX_STANDARD 26)\n' }, changes: true },
        { project: 'native_lib', target: 'install--unreal-5.6', edited: { 'Game/Plugins/Marker/Source/Marker.cpp': 'int marker();\n' }, changes: false },
        { project: 'native_lib', target: 'build', edited: { 'Engine/Engine/Build/Build.version': Formatter.formatJson({ ...ENGINE, PatchVersion: 1 }) }, changes: false },
        { project: 'Marker', target: 'test', edited: { 'Game/Source/Game/Game.cpp': '#include "Game.h"\n' }, changes: true },
    ])('$project hash changes ($changes) after editing $edited', async ({ project, target = 'build', base = {}, edited, changes }, { workspace }) => {
        const before = await workspace.hashed({ graph: await workspace.write({ ...BASE_FILES, ...base }).graph(plugin), project, target });
        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(plugin), project, target });

        expect(before === after).toBe(!changes);
    });
});
