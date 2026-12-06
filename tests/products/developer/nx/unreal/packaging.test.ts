import { chmodSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import plugin from '@rasm/nx-unreal';
import { execute as unreal } from '@rasm/nx-unreal/executors/unreal';
import { it, prependPath, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) => {
    const opened = ZipFile.openSync(join(workspace.root, archive));
    const entries = [...opened.keys()].toSorted();
    opened.closeSync();
    return entries;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal build, check, pack, and install', () => {
    it('caches binaries written in AdditionalPluginDirectories beside its own Binaries folder', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'games/Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "AdditionalPluginDirectories": ["../Shared"] }',
                'games/Game/Binaries/Mac/Game.dylib': 'library',
                'games/Shared/Lights/Binaries/Mac/Lights.dylib': 'library',
            })
            .graph(plugin);

        expect([...workspace.cached(graph, 'Game', 'build')].toSorted()).toStrictEqual(['games/Game/Binaries/Mac/Game.dylib', 'games/Shared/Lights/Binaries/Mac/Lights.dylib']);
    });

    it('builds nx.packages via cmake CLI without nested nx, runs Fab checks, packs a per-engine zip with EngineVersion rewritten, and installs to external hosts', async ({ workspace }) => {
        const log = join(workspace.root, 'commands.log');
        vi.stubEnv('FIXTURE_LOG', log);
        prependPath(join(workspace.root, '.bin'), {
            cmake: [
                String.raw`printf "cmake %s\n" "$*" >> "$FIXTURE_LOG"`,
                'case "$1" in',
                String.raw`  --preset) mkdir -p "$PWD/build/unreal/libs/native" && printf -- "-- Build files have been written to: %s/build/unreal\n" "$PWD" ;;`,
                '  --install) shift; shift; shift; mkdir -p "$1/lib" && printf "lib" > "$1/lib/native.a" ;;',
                'esac',
            ].join('\n'),
        });
        const uplugin = JSON.stringify(
            {
                FileVersion: 3,
                Version: 1,
                VersionName: '1.2.3',
                FabURL: 'https://www.fab.com/listings/00000000-0000-0000-0000-000000000000',
                Modules: [{ Name: 'Marker', Type: 'Runtime', PlatformAllowList: ['Mac', 'Linux'] }],
                nx: { packages: { 'Source/ThirdParty/Native': { project: 'native_lib', target: 'install', configuration: 'unreal' } } },
            },
            null,
            4,
        );
        workspace.write({
            '.gitignore': '.artifacts\n.bin\n*.log\nbuild\n',
            'CMakePresets.json': '{ "version": 8 }',
            'libs/native/project.json': '{ "name": "native_lib" }',
            'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'Engine/Engine/Build/BatchFiles/RunUAT.sh': [
                '#!/bin/sh',
                String.raw`printf "RunUAT %s\n" "$*" >> "$FIXTURE_LOG"`,
                'for arg in "$@"; do case "$arg" in -Package=*) pkg="${arg#-Package=}" ;; esac; done',
                'mkdir -p "$pkg/Source/ThirdParty/Native/Mac/lib"',
                'printf "lib" > "$pkg/Source/ThirdParty/Native/Mac/lib/native.a"',
                String.raw`printf "*\n" > "$pkg/Source/ThirdParty/Native/Mac/.gitignore"`,
            ].join('\n'),
            'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            'Plugins/Marker/Marker.uplugin': uplugin,
            'Plugins/Marker/Source/Marker/Marker.cpp': '// Copyright 2026 Rasm. All Rights Reserved.\nint marker() { return 0; }\n',
        });
        chmodSync(join(workspace.root, 'Engine/Engine/Build/BatchFiles/RunUAT.sh'), 0o755);
        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/unreal/{projectName}' });

        await workspace.execute(unreal, graph, 'Marker', 'build');
        await workspace.execute(unreal, graph, 'Marker', 'check');
        await workspace.execute(unreal, graph, 'Marker', 'pack');
        await workspace.execute(unreal, graph, 'Marker', 'install');

        const archive = '.artifacts/unreal/Marker/archive/Marker-5.6.zip';
        const commands = readFileSync(log, 'utf-8').trim().split('\n');

        expect(commands.some((line) => line.startsWith('cmake --preset unreal'))).toBe(true);
        expect(commands.some((line) => line.startsWith('RunUAT BuildPlugin'))).toBe(true);
        expect(listed(workspace, archive)).toStrictEqual(['Marker/Marker.uplugin', 'Marker/Source/Marker/Marker.cpp', 'Marker/Source/ThirdParty/Native/Mac/lib/native.a']);
        expect(existsSync(join(workspace.root, 'Game/Plugins/Marker/Source/ThirdParty/Native/Mac/lib/native.a'))).toBe(true);
    });

    it('reports Fab rule violations on check when copyright headers or FabURL are missing', async ({ workspace }) => {
        workspace.write({
            'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Bad", "Enabled": true }] }',
            'Game/Plugins/Bad/Bad.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0", "Modules": [{ "Name": "Bad" }] }',
            'Game/Plugins/Bad/Source/Bad/Bad.cpp': 'int bad() { return 1; }\n',
        });
        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/unreal/{projectName}' });

        await expect(workspace.execute(unreal, graph, 'Bad', 'check')).rejects.toThrow(/fails Fab store checks/u);
    });

    it('installs into available enabling hosts when another enabling host engine is absent and excludes generated ThirdParty .gitignore from Fab archives', async ({ workspace }) => {
        const uplugin = JSON.stringify(
            {
                FileVersion: 3,
                Version: 1,
                VersionName: '1.2.3',
                FabURL: 'https://www.fab.com/listings/00000000-0000-0000-0000-000000000000',
                Modules: [{ Name: 'Marker', Type: 'Runtime', PlatformAllowList: ['Mac', 'Linux'] }],
                nx: { packages: { 'Source/ThirdParty/Native': { project: 'native_lib' } } },
            },
            null,
            4,
        );
        workspace.write({
            '.gitignore': '.artifacts\n',
            'libs/native/project.json': '{ "name": "native_lib" }',
            'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'GamePresent/GamePresent.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            'GameMissing/GameMissing.uproject': '{ "FileVersion": 3, "EngineAssociation": "../NoEngine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            'Plugins/Marker/Marker.uplugin': uplugin,
            'Plugins/Marker/Source/Marker/Marker.cpp': '// Copyright 2026 Rasm. All Rights Reserved.\nint marker() { return 0; }\n',
            'Plugins/Marker/Source/ThirdParty/Native/Mac/.gitignore': '*\n',
            '.artifacts/unreal/Marker/package/5.6/Marker/Source/ThirdParty/Native/Mac/lib/native.a': 'lib',
        });
        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/unreal/{projectName}' });

        await workspace.execute(unreal, graph, 'Marker', 'pack');
        await workspace.execute(unreal, graph, 'Marker', 'install');

        expect(listed(workspace, '.artifacts/unreal/Marker/archive/Marker-5.6.zip')).toStrictEqual(['Marker/Marker.uplugin', 'Marker/Source/Marker/Marker.cpp', 'Marker/Source/ThirdParty/Native/Mac/lib/native.a']);
        expect(existsSync(join(workspace.root, 'GamePresent/Plugins/Marker/Source/ThirdParty/Native/Mac/lib/native.a'))).toBe(true);
        expect(existsSync(join(workspace.root, 'GameMissing/Plugins/Marker'))).toBe(false);
    });
});
