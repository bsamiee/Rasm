import plugin from '@rasm/nx-dotnet';
import { Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK = '<PackageReference Include="BenchmarkDotNet" />';
const CORE_REFERENCE = '<ProjectReference Include="../../libs/Core/Core.csproj" />';

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (properties: string, items: string) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net11.0</TargetFramework>${properties}</PropertyGroup><ItemGroup>${items}</ItemGroup></Project>`;

const DISCOVERY_FILES = {
    'tests/host/Host.csproj': project('<IsTestProject>true</IsTestProject><TestHost>metal</TestHost>', CORE_REFERENCE),
    'tests/cases/Cases.csproj': project('<IsTestProject>true</IsTestProject>', `${CORE_REFERENCE}<Content Include="../../shared/fixture.txt" Link="fixture.txt" />`),
    'shared/fixture.txt': 'external test input',
    'libs/Core/Core.csproj': project('', ''),
    'libs/Core/Entry.cs': 'internal sealed class Entry;',
    'bench/run/Run.csproj': project('<OutputType>Exe</OutputType>', BENCHMARK),
    'bench/library/Library.csproj': project('', BENCHMARK),
    'apps/tool/Tool.csproj': project('<OutputType>Exe</OutputType>', ''),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('discovered', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(DISCOVERY_FILES).graph(plugin) }));

describe('test host, benchmark, and affected discovery', () => {
    it('keeps host tests out of the ordinary test target and records metadata.host with zero tags', ({ discovered: { graph } }) => {
        const targets = (name: string) => graph.nodes[name]?.data.targets ?? {};
        const hostMetadata: unknown = graph.nodes['Host']?.data.metadata?.['host'];

        expect({ casesTest: targets('Cases')['test'], hostHasTest: 'test' in targets('Host'), hostTest: targets('Host')['test-host'], hostMetadata, hostTags: graph.nodes['Host']?.data.tags ?? [] }).toMatchObject({
            casesTest: { cache: true, options: { frameworks: ['net11.0'] } },
            hostHasTest: false,
            hostTest: { cache: false },
            hostMetadata: 'metal',
            hostTags: [],
        });
    });

    it('uses NxTestPackage for host tests without adding build, check or fix dependencies', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tests/installed/Installed.csproj': project('<IsTestProject>true</IsTestProject><TestHost>rhino</TestHost>', `${CORE_REFERENCE}<NxTestPackage Include="Plugin" />`),
                'libs/Core/Core.csproj': project('<IsPackable>true</IsPackable>', ''),
                'apps/Plugin/Plugin.csproj': project('<IsPackable>true</IsPackable>', ''),
                'apps/Plugin/Plugin.cs': 'class Plugin;',
                'libs/Core/Core.cs': 'class Core;',
            })
            .graph(plugin);
        const { tasks, dependencies } = createTaskGraph(graph, {}, ['Installed'], ['test-host'], undefined, {});
        const compile = createTaskGraph(graph, {}, ['Installed'], ['check', 'fix'], undefined, {});
        const affected = async (file: string) => {
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson: readNxJson(workspace.root), targets: ['build', 'check', 'fix', 'test-host'], touchedFiles: calculateFileChanges([file]) });
            return new Set([...affectedTaskIds].filter((id) => id.startsWith('Installed:')));
        };

        expect(new Set(Record.keys(compile.tasks))).toStrictEqual(new Set(['Installed:check', 'Installed:fix', 'Installed:build', 'Core:build']));
        await expect(affected('apps/Plugin/Plugin.cs')).resolves.toStrictEqual(new Set(['Installed:test-host']));
        await expect(affected('libs/Core/Core.cs')).resolves.toStrictEqual(new Set(['Installed:build', 'Installed:check', 'Installed:fix', 'Installed:test-host']));
        expect({ tasks: new Set(Record.keys(tasks)), hostTest: new Set(dependencies['Installed:test-host']?.map(({ id }) => id)) }).toStrictEqual({ tasks: new Set(['Installed:test-host', 'Installed:build', 'Core:build', 'Plugin:pack', 'Plugin:build']), hostTest: new Set(['Installed:build', 'Plugin:pack']) });
    });

    it('runs only executable benchmark projects as uncached Release benchmarks', ({ discovered: { graph } }) => {
        const benchmarks = Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['bench'] === undefined ? [] : [{ name, target: data.targets['bench'] }]));

        expect(benchmarks).toMatchObject([
            { name: 'Run', target: { executor: '@rasm/nx-dotnet:bench', cache: false, parallelism: false, options: { project: 'bench/run/Run.csproj', frameworks: ['net11.0'], configuration: 'Release' }, configurations: { update: { updateBaseline: true }, smoke: { profile: 'smoke' } } } },
        ]);
    });

    it('selects tests after changes to project references or linked runtime inputs and hashes linked runtime inputs', async ({ workspace }) => {
        const discovered = await workspace.write(DISCOVERY_FILES).graph(plugin);
        const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: discovered, nxJson: readNxJson(workspace.root), targets: ['test', 'test-host'], touchedFiles: calculateFileChanges(['libs/Core/Entry.cs']) });

        expect(affectedTaskIds).toStrictEqual(new Set(['Cases:test', 'Host:test-host']));

        const linked = await computeAffectedTasks({ projectGraph: discovered, nxJson: readNxJson(workspace.root), targets: ['test', 'test-host'], touchedFiles: calculateFileChanges(['shared/fixture.txt']) });

        expect(linked.affectedTaskIds).toStrictEqual(new Set(['Cases:test']));

        const hash = await workspace.hashed({ graph: discovered, project: 'Cases', target: 'test' });
        const edited = await workspace.write({ 'shared/fixture.txt': 'changed test input' }).graph(plugin);

        await expect(workspace.hashed({ graph: edited, project: 'Cases', target: 'test' })).resolves.not.toBe(hash);
    });
});
