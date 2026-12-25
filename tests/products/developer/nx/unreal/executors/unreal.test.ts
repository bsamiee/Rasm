import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { type } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { platform } from 'node:process';
import { ZipFile } from 'node:zlib';
import plugin from '@rasm/nx-unreal';
import { unrealExecutor } from '@rasm/nx-unreal/executors/unreal/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDescriptor = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ EngineVersion: Schema.String })));

// --- [FIXTURES] ------------------------------------------------------------------------

const HOST = type() === 'Darwin' ? 'Mac' : 'Linux';
const MARKER = { FileVersion: 3, Version: 1, VersionName: '1.2.3', FabURL: 'https://www.fab.com/listings/00000000-0000-0000-0000-000000000000', Modules: [{ Name: 'Marker', Type: 'Runtime', PlatformAllowList: ['Mac', 'Linux'] }] };
const NATIVE = { ...MARKER, nx: { packages: { 'Source/ThirdParty/Native': { root: 'libs/native' } } } };
const ENGINE = { MajorVersion: 5, MinorVersion: 6, PatchVersion: 0 };

const output = (project: string, ...folders: readonly string[]) => join('.artifacts', 'unreal', project, ...folders);
const prefix = output('native_lib', 'prefix', 'unreal', '5.6');
const packaged = output('Marker', 'package', [ENGINE.MajorVersion, ENGINE.MinorVersion].join('.'), 'Marker');

const it = Workspace.it
    .extend('running', ({ workspace }) => async (target: string, files: Readonly<Record<string, string | null>> = {}, project = 'Marker') => {
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n.bin\n*.log\n',
                'Engine/Engine/Build/Build.version': Formatter.formatJson(ENGINE),
                'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
                'Plugins/Marker/Marker.uplugin': Formatter.formatJson(MARKER),
                'Plugins/Marker/Source/Marker/Marker.cpp': '// Copyright 2026 Rasm. All Rights Reserved.\nint marker() { return 0; }\n',
                'libs/native/project.json': '{ "name": "native_lib" }',
                'libs/CMakePresets.json': Formatter.formatJson({
                    version: 10,
                    configurePresets: [{ name: 'unreal', generator: 'Ninja', binaryDir: '${sourceDir}/build/unreal$env{UNREAL_ENGINE_ROOT}', condition: { type: 'notEquals', lhs: '$env{UNREAL_ENGINE_ROOT}', rhs: '' } }],
                    buildPresets: [{ name: 'unreal', configurePreset: 'unreal' }],
                }),
            })
            .write(files)
            .graph(plugin, { outputPath: output('{projectName}') });
        return workspace.execute(unrealExecutor, { graph, project, target });
    })
    .extend('editing', ({ workspace }) => (state?: string, exitCode = 0) => {
        const report = state === undefined ? '' : `printf %s '${Formatter.formatJson({ tests: [{ fullTestPath: 'Marker.Lights', state }] })}' > "$reports/index.json"\n`;
        workspace
            .commands({ 'RunUBT.sh': 'true' }, { folder: 'Engine/Engine/Build/BatchFiles' })
            .commands({ 'UnrealEditor-Cmd': `for word in "$@"; do case "$word" in -ReportExportPath=*) reports="\${word#-ReportExportPath=}" ;; esac; done\nmkdir -p "$reports"\n${report}exit ${exitCode}` }, { folder: join('Engine/Engine/Binaries', HOST) });
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('build', () => {
    it('installs a native package into a prefix of its engine release, dropping files a later install lacks', async ({ workspace, running }) => {
        const native = (archive: string) => ({
            'Plugins/Marker/Marker.uplugin': Formatter.formatJson(NATIVE),
            'libs/CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(libs LANGUAGES NONE)\nadd_subdirectory(native)\n',
            'libs/native/CMakeLists.txt': `project(native LANGUAGES NONE)\nadd_custom_target(${archive} ALL COMMAND \${CMAKE_COMMAND} -E copy "$ENV{UNREAL_ENGINE_ROOT}/Engine/Build/Build.version" ${archive}.a)\ninstall(FILES "\${CMAKE_CURRENT_BINARY_DIR}/${archive}.a" DESTINATION lib)\n`,
        });

        await running('install--unreal-5.6', native('first'), 'native_lib');
        const { success } = await running('install--unreal-5.6', native('second'), 'native_lib');

        expect(success).toBe(true);
        expect(readdirSync(join(workspace.root, prefix), { encoding: 'utf-8', recursive: true }).toSorted()).toStrictEqual(['.gitignore', 'lib', 'lib/second.a']);
        expect(readFileSync(join(workspace.root, prefix, 'lib/second.a'), 'utf-8')).toBe(Formatter.formatJson(ENGINE));
    });

    it('packages the plug-in per engine release after staging each prefix under the engine host folder, its logs in a folder of that release', async ({ workspace, running }) => {
        const log = join(workspace.root, 'commands.log');
        workspace.commands({ 'RunUAT.sh': `printf '%s\\n' "$uebp_LogFolder" "$*" >> '${log}'\nfor word in "$@"; do case "$word" in -Package=*) pkg="\${word#-Package=}" ;; esac; done\nmkdir -p "$pkg/Binaries/Mac"\nprintf 'built' > "$pkg/Binaries/Mac/Marker.dylib"` }, { folder: 'Engine/Engine/Build/BatchFiles' });

        await running('build', { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson(NATIVE), [join(prefix, 'lib/native.a')]: 'lib' });

        const [logFolder = '', invocation = ''] = readFileSync(log, 'utf-8').trimEnd().split('\n');
        const packageDir = /-Package=(?<at>\S+)/v.exec(invocation)?.groups?.['at'] ?? '';
        const target = join(workspace.root, packaged);

        expect({
            logFolder,
            invocation: invocation.replace(packageDir, '<staged>'),
            stagedUnique: packageDir !== target && dirname(dirname(packageDir)) === dirname(target),
            productName: basename(packageDir),
            installed: readdirSync(dirname(target)).toSorted(),
            artifact: readFileSync(join(target, 'Binaries/Mac/Marker.dylib'), 'utf-8'),
            native: readFileSync(join(workspace.root, 'Plugins/Marker/Source/ThirdParty/Native', HOST, 'lib/native.a'), 'utf-8'),
        }).toStrictEqual({ logFolder: join(workspace.root, output('Marker', 'log', '5.6')), invocation: `BuildPlugin -Plugin=${join(workspace.root, 'Plugins/Marker/Marker.uplugin')} -Package=<staged> -StrictIncludes`, stagedUnique: true, productName: 'Marker', installed: ['Marker'], artifact: 'built', native: 'lib' });
    });

    it.for([
        { case: 'a project whose engine lacks Build.version', project: 'Game', files: { 'Engine/Engine/Build/Build.version': null }, refusal: /Game\.uproject: missing .*Build\.version/v },
        { case: 'a native package installing outside the plug-in', project: 'Marker', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, nx: { packages: { '../Outside': { root: 'libs/native' } } } }) }, refusal: /Marker\.uplugin: undecodable/v },
    ])('refuses $case', async ({ project, files, refusal }, { running }) => {
        await expect(running('build', files, project)).rejects.toSatisfy(matchError(refusal));
    });
});

describe('check', () => {
    it('passes a plug-in meeting each Fab rule, a folder FilterPlugin.ini lists included', async ({ running }) => {
        await expect(running('check', { 'Plugins/Marker/Docs/guide.txt': 'guide', 'Plugins/Marker/Config/FilterPlugin.ini': '[FilterPlugin]\n/Docs/...\n' })).resolves.toStrictEqual({ success: true });
    });

    it.for([
        { rule: '4.3.6.1.b', case: 'a source file opening with no copyright line', files: { 'Plugins/Marker/Source/Marker/Bare.cpp': 'int bare() { return 1; }\n' } },
        { rule: '4.3.6.1.b', case: 'a copyright line naming Epic Games', files: { 'Plugins/Marker/Source/Marker/Epic.h': '// Copyright Epic Games, Inc. All Rights Reserved.\n' } },
        { rule: '4.3.6.1.c', case: 'a descriptor declaring no module', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, Modules: [] }) } },
        { rule: '4.3.6.1.e', case: 'an installer in the plug-in', files: { 'Plugins/Marker/Resources/setup.exe': 'installer' } },
        { rule: '4.3.6.b', case: 'a module listing no platform', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, Modules: [{ Name: 'Marker', Type: 'Runtime' }] }) } },
        { rule: '4.3.6.c', case: 'a descriptor stating no FabURL', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, FabURL: undefined }) } },
        { rule: '4.3.6.d', case: 'an enabled plug-in of the workspace', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, Plugins: [{ Name: 'Shared', Enabled: true }] }), 'Plugins/Shared/Shared.uplugin': '{ "FileVersion": 3 }' } },
        { rule: '4.3.7.1.c', case: 'a file name holding a space', files: { 'Plugins/Marker/Resources/read me.txt': 'notes' } },
        { rule: '4.3.7.3.a', case: 'build output in the plug-in', files: { 'Plugins/Marker/Binaries/Mac/Marker.dylib': 'library' } },
        { rule: '4.3.7.3.b', case: 'a folder FilterPlugin.ini does not list', files: { 'Plugins/Marker/Docs/guide.txt': 'guide' } },
        { rule: '4.3.7.3.c', case: 'an archived path of 171 characters', files: { [`Plugins/Marker/Source/Marker/${'a'.repeat(146)}.txt`]: 'long' } },
        { rule: '4.3.7.3.d', case: 'a native package outside Source/ThirdParty', files: { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson({ ...MARKER, nx: { packages: { 'Source/Native': { root: 'libs/native' } } } }), [join(packaged, 'Source/Native/lib/native.a')]: 'lib' } },
    ])('refuses $case under Fab rule $rule', async ({ rule, files }, { running }) => {
        await expect(running('check', files)).rejects.toSatisfy(matchError(new RegExp(String.raw`^Plugins/Marker/Marker\.uplugin: refused[\s\S]*\(Fab ${RegExp.escape(rule)}\)`, 'v')));
    });
});

describe('pack', () => {
    it('archives the plug-in per engine with the native libraries it packaged, EngineVersion set to that engine, and no generated .gitignore', async ({ workspace, running }) => {
        await running('pack', { 'Plugins/Marker/Marker.uplugin': Formatter.formatJson(NATIVE), 'Plugins/Marker/Source/ThirdParty/Native/Mac/.gitignore': '*\n', [join(packaged, 'Source/ThirdParty/Native/Mac/lib/native.a')]: 'lib', [join(packaged, 'Source/ThirdParty/Native/Mac/.gitignore')]: '*\n' });

        using opened = ZipFile.openSync(join(workspace.root, output('Marker', 'archive', 'Marker-5.6.zip')));
        const archived = [[...opened.keys()].toSorted(), decodeDescriptor(opened.getSync('Marker/Marker.uplugin').contentSync().toString('utf-8')).EngineVersion];

        expect(archived).toStrictEqual([['Marker/Marker.uplugin', 'Marker/Source/Marker/Marker.cpp', 'Marker/Source/ThirdParty/Native/Mac/lib/native.a'], '5.6.0']);
    });
});

describe('install', () => {
    it('installs the package of its engine into each project enabling the plug-in, skipping one whose engine is absent', async ({ workspace, running }) => {
        await running('install', {
            'Game/Game.uproject': null,
            'Present/Present.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            'Absent/Absent.uproject': '{ "FileVersion": 3, "EngineAssociation": "../NoEngine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            [join(packaged, 'Binaries/Mac/Marker.dylib')]: 'library',
        });

        expect([...workspace.files('.artifacts')].filter((file) => file.includes('Marker.dylib')).toSorted()).toStrictEqual(['Present/Plugins/Marker/Binaries/Mac/Marker.dylib']);
    });

    it('hands a caller of its own system the commands that place the package in the checkout there, out of Git', async ({ workspace, running }) => {
        const commands = join(workspace.root, 'hand-back');
        vi.stubEnv('CALLER_PLATFORM', platform);
        vi.stubEnv('BOATPARTY_HAND_BACK', commands);
        await running('install', { 'Game/Plugins/Marker/Removed.txt': 'earlier', [join(packaged, 'Binaries/Mac/Marker.dylib')]: 'library' });
        const isUntouched = existsSync(join(workspace.root, 'Game/Plugins/Marker/Removed.txt'));

        workspace.commands({ boatparty: 'test -d kept/"$2" && mkdir -p "$(dirname "$3")" && mv kept/"$2" "$3"' }).write({ [join('kept', packaged, 'Binaries/Mac/Marker.dylib')]: 'fetched' });
        workspace.committed();
        execFileSync(...workspace.spawned('sh', [commands]));

        expect({ isUntouched, placed: Record.map({ library: 'Binaries/Mac/Marker.dylib', ignored: '.gitignore' }, (file) => readFileSync(join(workspace.root, 'Game/Plugins/Marker', file), 'utf-8')), removed: existsSync(join(workspace.root, 'Game/Plugins/Marker/Removed.txt')) }).toStrictEqual({
            isUntouched: true,
            placed: { library: 'fetched', ignored: '*\n' },
            removed: false,
        });
    });
});

describe('test', () => {
    it('passes where each enabling editor reports every automation test succeeding', async ({ editing, running }) => {
        editing('Success');

        await expect(running('test')).resolves.toStrictEqual({ success: true });
    });

    it.for([
        { case: 'a test fails', state: 'Fail', refusal: /Marker\.Lights Fail/v },
        { case: 'the editor writes no report', refusal: /automation failed/v },
        { case: 'the editor exits with a failure after a passing report', state: 'Success', exitCode: 1, refusal: /automation failed/v },
    ])('refuses where $case', async ({ state, exitCode, refusal }, { editing, running }) => {
        editing(state, exitCode);

        await expect(running('test')).rejects.toSatisfy(matchError(refusal));
    });
});
