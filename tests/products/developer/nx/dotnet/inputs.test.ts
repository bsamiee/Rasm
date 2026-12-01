import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { environment, taskGraph } from '@rasm/testing/nx';
import { Option } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { describe, expect, onTestFinished, vi } from 'vitest';
import { mode, node, report, reported as it } from '#/analyzer';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = '<Project Sdk="Microsoft.NET.Sdk" />\n';
const TARGETS = fileURLToPath(new URL('targets.ts', import.meta.resolve('@rasm/nx-dotnet/package.json')));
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
    'obj/Tests/Tests.sarif': '{ "runs": [] }',
    ...report([
        node('libs/Lib/Lib.csproj', { inputs: ['.globalconfig', 'Directory.Build.props'], loaded: ['Directory.Build.props'], evaluated: mode('Debug', { outputs: ['out/Lib'] }) }),
        node('tests/Tests/Tests.csproj', {
            test: true,
            inputs: ['.globalconfig', 'Directory.Build.props'],
            loaded: ['Directory.Build.props'],
            references: [{ root: 'libs/Lib', declared: 'tests/Tests/Tests.csproj', linked: true }],
            evaluated: mode('Debug', { outputs: ['out/Tests'], reports: ['obj/Tests/Tests.sarif'] }),
        }),
    ]),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasher = (root: string, graph: ProjectGraph, target: string, project = 'Lib') => {
    const tasks = taskGraph(graph, [project], [target]);
    const task = Option.getOrThrow(Option.fromUndefinedOr(tasks.tasks[`${project}:${target}`]));
    return async (set: Readonly<Record<string, string>>) => {
        const { value } = await createTaskHasher(graph, readNxJson(root)).hashTask(task, tasks, environment(root, set));
        return value;
    };
};

const stated = (folder: string, target: string) => ({ [`${folder}/package.json`]: JSON.stringify({ ...JSON.parse(readFileSync(join(import.meta.dirname, '../../../../..', folder, 'package.json'), 'utf-8')), scripts: { [target]: 'true' } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task hashes', () => {
    it.for(['build--dotnet', 'test--dotnet'])('hashes in %s each variable an NxEnvironmentInput item names, and no other', async (target, { workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { test: true, environment: ['HOST_INSTALLER'] })]) }).graph({ createNodes, createDependencies });
        const hashed = hasher(workspace.root, graph, target);

        const [first, next, unnamed, again] = [await hashed({ HOST_INSTALLER: 'host_1.exe' }), await hashed({ HOST_INSTALLER: 'host_2.exe' }), await hashed({ HOST_INSTALLER: 'host_1.exe', OTHER_INSTALLER: 'other.exe' }), await hashed({ HOST_INSTALLER: 'host_1.exe' })];

        expect([first === next, first === unnamed, first === again]).toStrictEqual([false, true, true]);
    });

    it.for(['build--dotnet', 'test--dotnet', 'check--dotnet-format'])('hashes in %s the output of each command an NxRuntimeInput item names', async (target, { workspace, analyzer }) => {
        const releases = ['generator', 'compiler'].map((tool) => join(analyzer.folder, `${tool}.release`));
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { test: true, runtime: releases.map((file) => `/bin/cat ${file}`) })]) }).graph({ createNodes, createDependencies });
        const hashed = hasher(workspace.root, graph, target);
        const releasing = (...versions: readonly string[]) => {
            releases.forEach((file, index) => writeFileSync(file, versions[index] ?? ''));
            return hashed({});
        };

        const [first, generated, compiled, again] = [await releasing('21.1.8', '23.1.0'), await releasing('21.1.9', '23.1.0'), await releasing('21.1.8', '23.1.6'), await releasing('21.1.8', '23.1.0')];

        expect([first === generated, first === compiled, first === again]).toStrictEqual([false, false, true]);
    });

    it.for(['build--dotnet', 'check--dotnet-format'])('hashes in %s the version of the SDK dotnet resolves', async (target, { workspace, analyzer }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj')]) }).graph({ createNodes, createDependencies });
        const hashed = hasher(workspace.root, graph, target);
        const resolving = (version: string) => {
            writeFileSync(join(analyzer.folder, 'version'), version);
            return hashed({});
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
        { edited: 'obj/Tests/Tests.sarif', text: '{ "runs": [{ "results": [] }] }', build: false, test: false },
    ])('hashes in test--dotnet the binaries the builds wrote and the files loading the test project reads, so editing $edited reruns the build ($build) and the tests ($test)', async ({ edited, text, build, test }, { workspace }) => {
        const before = await workspace.write(TESTED).graph({ createNodes, createDependencies });
        const [built, tested] = [await hasher(workspace.root, before, 'build--dotnet', 'Tests')({}), await hasher(workspace.root, before, 'test--dotnet', 'Tests')({})];

        const after = await workspace.write({ [edited]: text }).graph({ createNodes, createDependencies });

        expect([built !== (await hasher(workspace.root, after, 'build--dotnet', 'Tests')({})), tested !== (await hasher(workspace.root, after, 'test--dotnet', 'Tests')({}))]).toStrictEqual([build, test]);
    });

    it.for([
        { file: 'libs/App/App.csproj', bases: ['libs/App/bin', 'libs/App/obj'], edited: 'libs/App/Code.cs', changes: true },
        { file: 'libs/App/App.csproj', bases: ['libs/App/bin', 'libs/App/obj'], edited: 'libs/App/obj/App.AssemblyInfo.cs', changes: false },
    ])('changes the build hash of $file ($changes) after an edit to $edited, as files under its base output folders are what MSBuild writes', async ({ file, bases, edited, changes }, { workspace }) => {
        const before = await workspace.write({ [file]: PROJECT, [edited]: 'class Written;\n', ...report([node(file, { bases })]) }).graph({ createNodes, createDependencies });
        const built = await hasher(workspace.root, before, 'build--dotnet', 'App')({});

        const after = await workspace.write({ [edited]: 'class Rewritten;\n' }).graph({ createNodes, createDependencies });

        expect((await hasher(workspace.root, after, 'build--dotnet', 'App')({})) !== built).toBe(changes);
    });
});

describe('analyzer binary', () => {
    it('adds no edge from the plugin package to the project publishing into the analyzer folder, and no build of that project before upgrade--dotnet', async ({ workspace }) => {
        vi.resetModules();
        vi.doMock(TARGETS, async (actual) => ({ ...(await actual<Record<string, unknown>>()), ANALYZER: join(workspace.root, 'plugin/analyzer/dist/MsbuildAnalyzer.dll') }));
        onTestFinished(() => {
            vi.doUnmock(TARGETS);
        });
        const loaded = await import('@rasm/nx-dotnet');

        const graph = await workspace
            .write({
                'package.json': JSON.stringify({ name: '@fixture/root', workspaces: ['plugin'] }),
                'Workspace.slnx': '<Solution />\n',
                'plugin/package.json': JSON.stringify({ name: '@fixture/plugin' }),
                'plugin/analyzer/Analyzer.csproj': PROJECT,
                'plugin/analyzer/dist/MsbuildAnalyzer.dll': 'built',
                ...report([node('plugin/analyzer/Analyzer.csproj', { evaluated: mode('Release', { published: ['plugin/analyzer/dist'] }) })]),
            })
            .graph(loaded);

        expect([Object.keys(graph.nodes).toSorted(), graph.dependencies['@fixture/plugin'] ?? [], graph.nodes['@fixture/root']?.data.targets?.['upgrade--dotnet']?.dependsOn]).toStrictEqual([['@fixture/plugin', '@fixture/root', 'Analyzer'], [], undefined]);
    });

    it.for([
        { edited: `${PLUGIN}/analyzer/dist/MsbuildAnalyzer.dll`, text: 'rebuilt', pack: true, suite: true },
        { edited: `${PLUGIN}/analyzer/Program.cs`, text: 'return 1;\n', pack: false, suite: true },
        { edited: `${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`, text: '<Project Sdk="Microsoft.NET.Sdk">\n</Project>\n', pack: false, suite: true },
        { edited: `${PLUGIN}/analyzer/packages.lock.json`, text: '{ "version": 2, "dependencies": {} }\n', pack: false, suite: true },
        { edited: 'products/developer/roslyn/Rasm.Analyzers/Names.cs', text: 'namespace Rasm.Analyzers;\n\ninternal static class Edited;\n', pack: false, suite: false },
    ])('hashes the analyzer dll mise publishes into the package pack, and the dll and the sources mise publishes it from into the plugin suite, so editing $edited reruns the pack ($pack) and the suite ($suite)', async ({ edited, text, pack, suite }, { workspace }) => {
        const tasks = [
            ['@rasm/nx-dotnet', 'pack--pnpm'],
            ['@rasm/test-nx-dotnet', 'test--vitest'],
        ] as const;
        const before = await workspace
            .write({
                '.gitignore': 'dist/\n',
                'package.json': JSON.stringify({ name: '@fixture/root', workspaces: [PLUGIN, SUITE] }),
                ...stated(PLUGIN, 'pack--pnpm'),
                ...stated(SUITE, 'test--vitest'),
                [`${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`]: PROJECT,
                [`${PLUGIN}/analyzer/Program.cs`]: 'return 0;\n',
                [`${PLUGIN}/analyzer/packages.lock.json`]: '{ "version": 2 }\n',
                'products/developer/roslyn/Rasm.Analyzers/Names.cs': 'namespace Rasm.Analyzers;\n',
                [`${PLUGIN}/analyzer/dist/MsbuildAnalyzer.dll`]: 'built',
                ...report([node(`${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`)]),
            })
            .graph({ createNodes, createDependencies });
        const first = await Promise.all(tasks.map(([project, target]) => hasher(workspace.root, before, target, project)({})));

        const after = await workspace.write({ [edited]: text }).graph({ createNodes, createDependencies });

        await expect(Promise.all(tasks.map(async ([project, target], index) => (await hasher(workspace.root, after, target, project)({})) !== first[index]))).resolves.toStrictEqual([pack, suite]);
    });
});
