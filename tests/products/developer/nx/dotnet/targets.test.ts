import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { platform } from 'node:process';
import plugin from '@rasm/nx-dotnet';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { format as formatter } from '@rasm/nx-dotnet/executors/format/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, Schema, Struct } from 'effect';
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

const formatProject = async (workspace: Workspace, files: Parameters<Workspace['write']>[0]) => {
    const graph = await workspace.write(files).graph(plugin);
    const task = { graph, project: 'a' };
    await Promise.all(Record.keys(graph.nodes).map((name) => workspace.execute(runCommands, { graph, project: name, target: 'restore' })));
    return {
        graph,
        compile: (buildProjectReferences?: boolean) => workspace.execute(build, { ...task, target: 'build' }, buildProjectReferences === undefined ? undefined : { buildProjectReferences }).then(Struct.get('result')),
        format: (target: 'check--dotnet' | 'fix') => workspace.execute(formatter, { ...task, target }).then(Struct.get('result')),
        checked: (configuration?: string) => workspace.execute(runCommands, { ...task, target: 'check--msbuild', configuration }),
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

        expect(tasks('check').toSorted()).toStrictEqual(['a:build', 'a:check', 'a:check--dotnet']);
        expect(tasks('fix')).not.toContain('a:build');
        expect(before.success).toBe(false);
        expect(before.terminalOutput).toContain('IDE0005');
        expect(before.terminalOutput).toContain('IDE0008');
        await expect(compile()).resolves.toMatchObject({ success: true });
    });

    it('checks, fixes, and re-checks linked source without editing a nested referenced project', async ({ workspace }) => {
        const unformatted = 'namespace Shared;\n\nstatic class Linked;\n';
        const formatted = 'namespace Shared;\n\ninternal static class Linked;\n';
        const { compile, format } = await formatProject(workspace, {
            '.editorconfig': ACCESSIBILITY,
            'a/a.csproj': project('', '<ProjectReference Include="nested/nested.csproj" /><Compile Remove="nested/**" /><Compile Include="../shared/Linked.cs" Link="Linked.cs" />'),
            'a/nested/nested.csproj': project('', ''),
            'a/nested/Dependency.cs': DEPENDENCY,
            'shared/Linked.cs': unformatted,
        });

        await expect(compile(true)).resolves.toMatchObject({ success: true });
        await expect(format('check--dotnet')).resolves.toMatchObject({ success: false });

        const untouchedAfterCheck = readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8');

        const fixed = await format('fix');
        const checkedAfterFix = await format('check--dotnet');

        expect({ untouchedAfterCheck, fixed, checkedAfterFix, linked: readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'), nested: readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8') }).toStrictEqual({
            untouchedAfterCheck: unformatted,
            fixed: { success: true, terminalOutput: '' },
            checkedAfterFix: { success: true, terminalOutput: '' },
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

        await expect(format('check--dotnet')).resolves.toMatchObject({ success: false });
    });

    it('runs each NxCheckTarget in the configuration the check runs in', async ({ workspace }) => {
        const { compile, checked } = await formatProject(workspace, {
            'a/a.csproj': project('', '<NxCheckTarget Include="Refuse" />').replace('</Project>', `<Target Name="Refuse"><Error Condition="'$(Configuration)' == 'Release'" Text="refused in $(Configuration)" /></Target></Project>`),
            'a/Formatted.cs': 'namespace A;\n\ninternal static class Formatted;\n',
        });
        await compile();

        await expect(checked()).resolves.toStrictEqual({ success: true });
        await expect(checked('release')).rejects.toThrow(/refused in Release/v);
    });

    it('groups format style runs by compilerDependencies, isolates failing siblings, and fails projects reported only in report.json', async ({ workspace, report, scratch }) => {
        const graph = await workspace
            .write({
                'libs/Clean/Clean.cs': 'namespace Clean;\ninternal static class Clean;\n',
                'libs/Dirty/Dirty.cs': 'namespace Dirty;\nstatic class Dirty;\n',
                'libs/Reported/Reported.cs': 'namespace Reported;\nstatic class Reported;\n',
                'libs/Extra/Extra.cs': 'namespace Extra;\ninternal static class Extra;\n',
                ...report({
                    'libs/Clean/Clean.csproj': { references: [{ root: 'tools/A', declared: 'libs/Clean/Clean.csproj', linked: false, copied: false, namedOutput: true }] },
                    'libs/Dirty/Dirty.csproj': { references: [{ root: 'tools/A', declared: 'libs/Dirty/Dirty.csproj', linked: false, copied: false, namedOutput: true }] },
                    'libs/Reported/Reported.csproj': { references: [{ root: 'tools/A', declared: 'libs/Reported/Reported.csproj', linked: false, copied: false, namedOutput: true }] },
                    'libs/Extra/Extra.csproj': { references: [{ root: 'tools/B', declared: 'libs/Extra/Extra.csproj', linked: false, copied: false, namedOutput: true }] },
                }),
            })
            .graph(plugin);
        const log = join(scratch('dotnet-format-cohorts-'), 'runs.log');
        const dirtyProject = join(workspace.root, 'libs/Dirty/Dirty.csproj');
        const reportedFile = join(workspace.root, 'libs/Reported/Reported.cs');
        const reportJson = Formatter.formatJson([{ FilePath: reportedFile, FileChanges: [{ LineNumber: 2, CharNumber: 1, FormatDescription: 'warning IDE0040: Accessibility modifiers required' }] }]);
        workspace.commands({
            dotnet: [
                '[ "$1" = "--version" ] && echo 10.0.100 && exit 0',
                '[ "$1" = "restore" ] && exit 0',
                'report=""',
                'prev=""',
                'for arg in "$@"; do [ "$prev" = "--report" ] && report="$arg"; prev="$arg"; done',
                `printf '%s\\n' "$*" >> '${log}'`,
                `case " $* " in *" libs/Dirty/ "*) printf '%s\\n' '${dirtyProject}(2,1): warning IDE0040: Accessibility modifiers required [${dirtyProject}]' >&2; [ -n "$report" ] && printf '%s' '${reportJson}' > "$report"; exit 2 ;; esac`,
            ].join('\n'),
        });

        const checkGraph = { ...graph, nodes: Record.map(graph.nodes, (node) => ({ ...node, data: { ...node.data, targets: Record.map(node.data.targets ?? {}, (config, name) => (name === 'check--dotnet' ? { ...config, dependsOn: [] } : config)) } })) };
        const ran = await workspace.batch(formatter, { graph: checkGraph, projects: ['Clean', 'Dirty', 'Reported', 'Extra'], target: 'check--dotnet' });
        const runs = readFileSync(log, 'utf-8').trim().split('\n');

        expect({ runs: runs.length, outcomes: Record.map(ran, ({ success }) => success), reportedOutput: ran['Reported:check--dotnet']?.terminalOutput }).toStrictEqual({
            runs: 2,
            outcomes: { 'Clean:check--dotnet': true, 'Dirty:check--dotnet': false, 'Reported:check--dotnet': false, 'Extra:check--dotnet': true },
            reportedOutput: `${reportedFile}(2,1): warning IDE0040: Accessibility modifiers required`,
        });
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

        expect(new Set(Record.keys(compile.tasks))).toStrictEqual(new Set(['Installed:check', 'Installed:check--dotnet', 'Installed:fix', 'Installed:build', 'Core:build']));
        await expect(affected('apps/Plugin/Plugin.cs')).resolves.toStrictEqual(new Set(['Installed:test-host']));
        await expect(affected('libs/Core/Core.cs')).resolves.toStrictEqual(new Set(['Installed:build', 'Installed:check', 'Installed:fix', 'Installed:test-host']));
        expect({ tasks: new Set(Record.keys(tasks)), hostTest: new Set(dependencies['Installed:test-host']?.map(({ id }) => id)) }).toStrictEqual({ tasks: new Set(['Installed:test-host', 'Installed:build', 'Core:build', 'Plugin:pack', 'Plugin:build']), hostTest: new Set(['Installed:build', 'Plugin:pack']) });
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

    it('omits pack and nx-release-publish for foreign native runtimes and preserves testResults cleanup on foreign suites', async ({ workspace, report }) => {
        const foreign = platform === 'darwin' ? { platform: 'Windows', runtime: 'win-x64' } : { platform: 'macOS', runtime: 'osx-arm64' };
        const graph = await workspace
            .write(
                report({
                    'libs/Native/Native.csproj': { packable: true, version: '0.1.0', nativeRuntimes: [foreign.runtime] },
                    'tests/Foreign/Foreign.csproj': { test: true, platforms: [foreign.platform], testResults: '.artifacts/dotnet/test/Foreign' },
                    'bench/ForeignBench/ForeignBench.csproj': { benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: foreign.platform, arguments: [], suite: '' }] },
                }),
            )
            .graph(plugin);
        const nativeTargets = graph.nodes['Native']?.data.targets ?? {};
        const foreignTargets = graph.nodes['Foreign']?.data.targets ?? {};
        const cleanPatterns = Schema.decodeUnknownOption(Schema.Struct({ patterns: Schema.Array(Schema.String) }))(foreignTargets['clean']?.options).pipe(
            Option.map(Struct.get('patterns')),
            Option.getOrElse(() => []),
        );

        expect({ nativePack: 'pack' in nativeTargets, nativePublish: 'nx-release-publish' in nativeTargets, foreignTest: 'test' in foreignTargets, foreignBench: 'bench' in (graph.nodes['ForeignBench']?.data.targets ?? {}), cleanPatterns }).toStrictEqual({
            nativePack: false,
            nativePublish: false,
            foreignTest: false,
            foreignBench: false,
            cleanPatterns: ['.artifacts/dotnet/test/Foreign'],
        });
    });
});
