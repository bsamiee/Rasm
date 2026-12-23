import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [FIXTURES] ------------------------------------------------------------------------

const ACCESSIBILITY = 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n';
const DEPENDENCY = 'namespace Nested;\n\nstatic class Dependency;\n';
const FRAMEWORKS = ['net10.0', 'net11.0'] as const;
const BENCHMARK = '<PackageReference Include="BenchmarkDotNet" />';
const CORE_REFERENCE = '<ProjectReference Include="../../libs/Core/Core.csproj" />';

const project = (properties: string, items: string) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net11.0</TargetFramework>${properties}</PropertyGroup><ItemGroup>${items}</ItemGroup></Project>`;

const formatProject = async (workspace: Workspace, files: Parameters<Workspace['write']>[0], formatTempDir?: string) => {
    const graph = await workspace.write(files).graph(plugin, formatTempDir === undefined ? undefined : { formatTempDir });
    const task = { graph, project: 'a' };
    await Promise.all(Record.keys(graph.nodes).map((name) => workspace.execute(runCommands, { graph, project: name, target: 'restore' })));
    return {
        graph,
        compile: (buildProjectReferences?: boolean) => workspace.execute(build, { ...task, target: 'build' }, buildProjectReferences === undefined ? undefined : { buildProjectReferences }).then(Struct.get('result')),
        format: (target: 'check' | 'fix', configuration?: string) => workspace.execute(runCommands, { ...task, target: target === 'check' ? 'check--dotnet' : target, configuration }),
    };
};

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

const it = test.extend('discovered', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(DISCOVERY_FILES).graph(plugin) }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('format project', () => {
    it('reports unused imports and implicit locals through the build that check depends on, and lets fix run on a failing project', async ({ workspace }) => {
        const { graph, compile, format } = await formatProject(workspace, {
            '.editorconfig': 'root = true\n\n[*.cs]\ndotnet_diagnostic.IDE0005.severity = error\ndotnet_diagnostic.IDE0008.severity = error\n',
            'Directory.Build.props': '<Project><PropertyGroup><EnforceCodeStyleInBuild>true</EnforceCodeStyleInBuild><GenerateDocumentationFile>true</GenerateDocumentationFile></PropertyGroup></Project>',
            'a/a.csproj': project('', ''),
            'a/Imports.cs': 'using System.IO;\n\nnamespace A;\n\ninternal static class Example { internal static int Read() { var number = 1; return number; } }\n',
        });
        const tasks = (target: string) => Object.keys(createTaskGraph(graph, {}, ['a'], [target], undefined, {}).tasks);
        const before = await compile();

        await format('fix');

        expect(tasks('check').toSorted()).toStrictEqual(['a:build', 'a:check', 'a:check--dotnet', 'a:restore']);
        expect(tasks('fix')).not.toContain('a:build');
        expect(before.success).toBe(false);
        expect(before.terminalOutput).toContain('IDE0005');
        expect(before.terminalOutput).toContain('IDE0008');
        await expect(compile()).resolves.toMatchObject({ success: true });
    });

    it('checks, fixes, and re-checks linked source without editing a nested referenced project while preparing formatTempDir', async ({ workspace }) => {
        const unformatted = 'namespace Shared;\n\nstatic class Linked;\n';
        const formatted = 'namespace Shared;\n\ninternal static class Linked;\n';
        const { compile, format } = await formatProject(
            workspace,
            {
                '.editorconfig': ACCESSIBILITY,
                'a/a.csproj': project('', '<ProjectReference Include="nested/nested.csproj" /><Compile Remove="nested/**" /><Compile Include="../shared/Linked.cs" Link="Linked.cs" />'),
                'a/nested/nested.csproj': project('', ''),
                'a/nested/Dependency.cs': DEPENDENCY,
                'shared/Linked.cs': unformatted,
            },
            '.cache/dotnet-format',
        );

        await expect(compile(true)).resolves.toMatchObject({ success: true });
        await expect(format('check')).rejects.toThrow(/exited 2/v);

        const untouchedAfterCheck = readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8');

        const fixed = await format('fix');
        const checkedAfterFix = await format('check');

        expect({ untouchedAfterCheck, fixed, checkedAfterFix, tempDirCreated: existsSync(join(workspace.root, '.cache/dotnet-format')), linked: readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'), nested: readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8') }).toStrictEqual({
            untouchedAfterCheck: unformatted,
            fixed: { success: true },
            checkedAfterFix: { success: true },
            tempDirCreated: true,
            linked: formatted,
            nested: DEPENDENCY,
        });
    });

    it('checks source compiled only by the second target framework for multi-targeted projects', async ({ workspace }) => {
        const { compile, format } = await formatProject(workspace, {
            '.editorconfig': ACCESSIBILITY,
            'a/a.csproj': `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>${FRAMEWORKS.join(';')}</TargetFrameworks><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup><ItemGroup><Compile Include="$(TargetFramework).cs" /></ItemGroup></Project>\n`,
            'a/net10.0.cs': 'namespace A;\n\ninternal static class ForTen;\n',
            'a/net11.0.cs': 'namespace A;\n\nstatic class ForEleven;\n',
        });
        await compile();

        await expect(format('check')).rejects.toThrow(/exited 2/v);
    });

    it('runs each NxCheckTarget in the configuration the check runs in, after the style check', async ({ workspace }) => {
        const { compile, format } = await formatProject(workspace, {
            'a/a.csproj': project('', '<NxCheckTarget Include="Refuse" />').replace('</Project>', `<Target Name="Refuse"><Error Condition="'$(Configuration)' == 'Release'" Text="refused in $(Configuration)" /></Target></Project>`),
            'a/Formatted.cs': 'namespace A;\n\ninternal static class Formatted;\n',
        });
        await compile();

        await expect(format('check')).resolves.toStrictEqual({ success: true });
        await expect(format('check', 'release')).rejects.toThrow(/exited 1/v);
    });
});

describe('test host, benchmark, and affected discovery', () => {
    it('runs a TestHost project through uncached test-host alone, naming its host in metadata.host, beside cached tests of an ordinary test project', ({ discovered: { graph } }) => {
        const targets = (name: string) => graph.nodes[name]?.data.targets ?? {};
        const host: unknown = graph.nodes['Host']?.data.metadata?.['host'];

        expect({ cases: targets('Cases')['test'], hosted: 'test' in targets('Host'), hostTest: targets('Host')['test-host'], host }).toMatchObject({ cases: { cache: true }, hosted: false, hostTest: { cache: false }, host: 'metal' });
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

        expect(new Set(Record.keys(compile.tasks))).toStrictEqual(new Set(['Installed:check', 'Installed:check--dotnet', 'Installed:fix', 'Installed:build', 'Installed:restore', 'Core:build', 'Core:restore']));
        await expect(affected('apps/Plugin/Plugin.cs')).resolves.toStrictEqual(new Set(['Installed:test-host']));
        await expect(affected('libs/Core/Core.cs')).resolves.toStrictEqual(new Set(['Installed:build', 'Installed:check', 'Installed:fix', 'Installed:test-host']));
        expect({ tasks: new Set(Record.keys(tasks)), hostTest: new Set(dependencies['Installed:test-host']?.map(({ id }) => id)) }).toStrictEqual({
            tasks: new Set(['Installed:test-host', 'Installed:build', 'Installed:restore', 'Core:build', 'Core:restore', 'Plugin:pack', 'Plugin:build', 'Plugin:restore']),
            hostTest: new Set(['Installed:build', 'Plugin:pack']),
        });
    });

    it('runs only executable benchmark projects as uncached Release benchmarks', ({ discovered: { graph } }) => {
        const benchmarks = Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['bench'] === undefined ? [] : [{ name, target: data.targets['bench'] }]));

        expect(benchmarks).toMatchObject([{ name: 'Run', target: { cache: false, parallelism: false, options: { project: 'bench/run/Run.csproj', configuration: 'Release' } } }]);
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
