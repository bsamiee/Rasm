import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { type ProjectGraph, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import plugin from '@rasm/nx-dotnet';
import { environment, type Workspace } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';
import { mode, node, report, reported as it } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = '<Project Sdk="Microsoft.NET.Sdk" />\n';
const PLUGIN = 'products/developer/nx/dotnet';
const SUITE = 'tests/products/developer/nx/dotnet';
const TESTED = {
    'libs/Lib/Lib.csproj': PROJECT,
    'libs/Lib/Code.cs': 'class Code;\n',
    'tests/Tests/Tests.csproj': PROJECT,
    'tests/Tests/Case.cs': 'class Case;\n',
    'Directory.Build.props': '<Project />\n',
    '.globalconfig': 'is_global = true\n',
    'out/Lib/Lib.dll': 'lib',
    'out/Tests/Tests.dll': 'tests',
    ...report([
        node('libs/Lib/Lib.csproj', { inputs: ['.globalconfig', 'Directory.Build.props'], testInputs: ['Directory.Build.props'], evaluated: mode('Debug', { outputs: ['out/Lib'] }) }),
        node('tests/Tests/Tests.csproj', {
            test: true,
            inputs: ['.globalconfig', 'Directory.Build.props'],
            testInputs: ['Directory.Build.props'],
            references: [{ root: 'libs/Lib', declared: 'tests/Tests/Tests.csproj', linked: true }],
            evaluated: mode('Debug', { outputs: ['out/Tests'] }),
        }),
    ]),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, project: string, target: string, set: Readonly<Record<string, string>> = {}) => workspace.hashed(graph, project, target, undefined, environment(workspace.root, set));

const stated = (folder: string, target: string, inferred: Readonly<Record<string, TargetConfiguration>> = {}) => {
    const manifest = readJsonFile<PackageJson>(join(import.meta.dirname, '../../../../..', folder, 'package.json'));
    return { [`${folder}/package.json`]: JSON.stringify({ ...manifest, scripts: { [target]: 'true' }, nx: { ...manifest.nx, targets: { ...manifest.nx?.targets, ...inferred } } }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task hashes', () => {
    it.for(['build', 'test'])('hashes in %s each variable an NxEnvironmentInput item names, and no other', async (target, { workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { test: true, environment: ['HOST_INSTALLER'] })]) }).graph(plugin);

        const [first, next, unnamed, again] = [
            await hashed(workspace, graph, 'Lib', target, { HOST_INSTALLER: 'host_1.exe' }),
            await hashed(workspace, graph, 'Lib', target, { HOST_INSTALLER: 'host_2.exe' }),
            await hashed(workspace, graph, 'Lib', target, { HOST_INSTALLER: 'host_1.exe', OTHER_INSTALLER: 'other.exe' }),
            await hashed(workspace, graph, 'Lib', target, { HOST_INSTALLER: 'host_1.exe' }),
        ];

        expect([first === next, first === unnamed, first === again]).toStrictEqual([false, true, true]);
    });

    it.for(['build', 'check'])('hashes in %s the version of the SDK dotnet resolves', async (target, { workspace, analyzer }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj')]) }).graph(plugin);
        const resolving = (version: string) => {
            writeFileSync(join(analyzer.folder, 'version'), version);
            return hashed(workspace, graph, 'Lib', target);
        };

        const [first, next, again] = [await resolving('10.0.100'), await resolving('11.0.100'), await resolving('10.0.100')];

        expect([first === next, first === again]).toStrictEqual([false, true]);
    });

    it.for([
        { edited: '.globalconfig', text: 'is_global = true\ndotnet_diagnostic.CA1000.severity = none\n', build: true, test: false },
        { edited: 'Directory.Build.props', text: '<Project><PropertyGroup><Deterministic>true</Deterministic></PropertyGroup></Project>\n', build: true, test: true },
        { edited: 'tests/Tests/Case.cs', text: 'class Case { }\n', build: true, test: true },
        { edited: 'libs/Lib/Code.cs', text: 'class Code { }\n', build: true, test: false },
        { edited: 'out/Lib/Lib.dll', text: 'lib rebuilt', build: false, test: true },
        { edited: 'out/Tests/Tests.dll', text: 'tests rebuilt', build: false, test: true },
    ])('hashes in test the binaries the builds wrote and the files loading the test project reads, so editing $edited reruns the build ($build) and the tests ($test)', async ({ edited, text, build, test }, { workspace }) => {
        const before = await workspace.write(TESTED).graph(plugin);
        const [built, tested] = [await hashed(workspace, before, 'Tests', 'build'), await hashed(workspace, before, 'Tests', 'test')];

        const after = await workspace.write({ [edited]: text }).graph(plugin);

        expect([built !== (await hashed(workspace, after, 'Tests', 'build')), tested !== (await hashed(workspace, after, 'Tests', 'test'))]).toStrictEqual([build, test]);
    });

    it.for([
        { file: 'libs/App/App.csproj', bases: ['libs/App/bin', 'libs/App/obj'], edited: 'libs/App/Code.cs', changes: true },
        { file: 'libs/App/App.csproj', bases: ['libs/App/bin', 'libs/App/obj'], edited: 'libs/App/obj/App.AssemblyInfo.cs', changes: false },
    ])('changes the build hash of $file ($changes) after an edit to $edited, as files under its base output folders are what MSBuild writes', async ({ file, bases, edited, changes }, { workspace }) => {
        const before = await workspace.write({ [file]: PROJECT, [edited]: 'class Written;\n', ...report([node(file, { bases })]) }).graph(plugin);
        const built = await hashed(workspace, before, 'App', 'build');

        const after = await workspace.write({ [edited]: 'class Rewritten;\n' }).graph(plugin);

        expect((await hashed(workspace, after, 'App', 'build')) !== built).toBe(changes);
    });
});

describe('analyzer binary', () => {
    it.for([
        { edited: `${PLUGIN}/analyzer/dist/MsbuildAnalyzer.dll`, text: 'rebuilt' },
        { edited: `${PLUGIN}/analyzer/Program.cs`, text: 'return 1;\n' },
        { edited: `${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`, text: '<Project Sdk="Microsoft.NET.Sdk">\n</Project>\n' },
        { edited: `${PLUGIN}/analyzer/packages.lock.json`, text: '{ "version": 2, "dependencies": {} }\n' },
    ])('hashes $edited into the plugin suite test target without a duplicate build--mise target', async ({ edited, text }, { workspace }) => {
        const before = await workspace
            .write({
                '.gitignore': 'dist/\n',
                'package.json': JSON.stringify({ name: '@fixture/root', workspaces: [PLUGIN, SUITE] }),
                ...stated(PLUGIN, 'pack'),
                ...stated(SUITE, 'test'),
                [`${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`]: PROJECT,
                [`${PLUGIN}/analyzer/Program.cs`]: 'return 0;\n',
                [`${PLUGIN}/analyzer/packages.lock.json`]: '{ "version": 2 }\n',
                [`${PLUGIN}/analyzer/dist/MsbuildAnalyzer.dll`]: 'built',
                ...report([node(`${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`)]),
            })
            .graph(plugin);
        const first = await hashed(workspace, before, '@rasm/test-nx-dotnet', 'test');

        const after = await workspace.write({ [edited]: text }).graph(plugin);

        expect(after.nodes['@rasm/nx-dotnet']?.data.targets).not.toHaveProperty('build--mise');
        await expect(hashed(workspace, after, '@rasm/test-nx-dotnet', 'test')).resolves.not.toBe(first);
    });
});
