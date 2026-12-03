import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type ProjectGraph, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { environment, taskGraph } from '@rasm/testing/nx';
import { Option } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect, onTestFinished, vi } from 'vitest';
import { mode, node, report, reported as it } from '#/analyzer';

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
    ...report([
        node('libs/Lib/Lib.csproj', { inputs: ['.globalconfig', 'Directory.Build.props'], loaded: ['Directory.Build.props'], evaluated: mode('Debug', { outputs: ['out/Lib'] }) }),
        node('tests/Tests/Tests.csproj', {
            test: true,
            inputs: ['.globalconfig', 'Directory.Build.props'],
            loaded: ['Directory.Build.props'],
            references: [{ root: 'libs/Lib', declared: 'tests/Tests/Tests.csproj', linked: true }],
            evaluated: mode('Debug', { outputs: ['out/Tests'] }),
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

const stated = (folder: string, target: string, inferred: Readonly<Record<string, TargetConfiguration>> = {}) => {
    const manifest = readJsonFile<PackageJson>(join(import.meta.dirname, '../../../../..', folder, 'package.json'));
    return { [`${folder}/package.json`]: JSON.stringify({ ...manifest, scripts: { [target]: 'true' }, nx: { ...manifest.nx, targets: { ...manifest.nx?.targets, ...inferred } } }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task hashes', () => {
    it.for(['build--dotnet', 'test--dotnet'])('hashes in %s each variable an NxEnvironmentInput item names, and no other', async (target, { workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { test: true, environment: ['HOST_INSTALLER'] })]) }).graph({ createNodes, createDependencies });
        const hashed = hasher(workspace.root, graph, target);

        const [first, next, unnamed, again] = [await hashed({ HOST_INSTALLER: 'host_1.exe' }), await hashed({ HOST_INSTALLER: 'host_2.exe' }), await hashed({ HOST_INSTALLER: 'host_1.exe', OTHER_INSTALLER: 'other.exe' }), await hashed({ HOST_INSTALLER: 'host_1.exe' })];

        expect([first === next, first === unnamed, first === again]).toStrictEqual([false, true, true]);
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

describe('compile check', () => {
    it('checks the project through the build--dotnet compile, whose MSBuild run fails on each finding TreatWarningsAsErrors raises, running no task of its own, and runs format fixes one at a time beside concurrent format checks', async ({ workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj')]) }).graph({ createNodes, createDependencies });

        const { tasks } = taskGraph(graph, ['Lib'], ['check', 'fix--dotnet-format']);

        expect(Object.fromEntries(Object.entries(tasks).map(([id, { target }]) => [id, graph.nodes[target.project]?.data.targets?.[target.target]?.executor]))).toStrictEqual({
            'Lib:build--dotnet': '@rasm/nx-dotnet:build',
            'Lib:check': 'nx:noop',
            'Lib:check--dotnet-build': 'nx:noop',
            'Lib:check--dotnet-format': '@rasm/nx-dotnet:format',
            'Lib:fix--dotnet-format': '@rasm/nx-dotnet:format',
        });
        expect([tasks['Lib:check--dotnet-format']?.parallelism, tasks['Lib:fix--dotnet-format']?.parallelism]).toStrictEqual([true, false]);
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
        { edited: `${PLUGIN}/analyzer/dist/MsbuildAnalyzer.dll`, text: 'rebuilt', published: false, pack: true, suite: true },
        { edited: `${PLUGIN}/analyzer/Program.cs`, text: 'return 1;\n', published: true, pack: false, suite: true },
        { edited: `${PLUGIN}/analyzer/MsbuildAnalyzer.csproj`, text: '<Project Sdk="Microsoft.NET.Sdk">\n</Project>\n', published: true, pack: false, suite: true },
        { edited: `${PLUGIN}/analyzer/packages.lock.json`, text: '{ "version": 2, "dependencies": {} }\n', published: true, pack: false, suite: true },
        { edited: 'products/developer/roslyn/Rasm.Analyzers/Names.cs', text: 'namespace Rasm.Analyzers;\n\ninternal static class Edited;\n', published: true, pack: false, suite: false },
    ])(
        'selects build--mise ($published) after editing $edited, and hashes the analyzer dll mise publishes into the package pack, and the dll and the sources mise publishes it from into the plugin suite, so the edit reruns the pack ($pack) and the suite ($suite)',
        async ({ edited, text, published, pack, suite }, { workspace }) => {
            const tasks = [
                ['@rasm/nx-dotnet', 'pack--pnpm'],
                ['@rasm/test-nx-dotnet', 'test--vitest'],
            ] as const;
            const before = await workspace
                .write({
                    '.gitignore': 'dist/\n',
                    'package.json': JSON.stringify({ name: '@fixture/root', workspaces: [PLUGIN, SUITE] }),
                    ...stated(PLUGIN, 'pack--pnpm', { 'pack--pnpm': { dependsOn: ['build--*'], inputs: ['default', { dependentTasksOutputFiles: '**/*' }] } }),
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
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: after, nxJson: readNxJson(workspace.root), targets: ['build--mise'], touchedFiles: calculateFileChanges([edited]) });

            expect(affectedTaskIds.has('@rasm/nx-dotnet:build--mise')).toBe(published);
            await expect(Promise.all(tasks.map(async ([project, target], index) => (await hasher(workspace.root, after, target, project)({})) !== first[index]))).resolves.toStrictEqual([pack, suite]);
        },
    );
});
