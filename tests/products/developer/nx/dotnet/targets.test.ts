import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { platform } from 'node:process';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { buildExecutor } from '@rasm/nx-dotnet/executors/build/executor';
import { formatExecutor } from '@rasm/nx-dotnet/executors/format/executor';
import { runExecutor } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Predicate, Record, Schema, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [FIXTURES] ------------------------------------------------------------------------

const ACCESSIBILITY = 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n';
const BENCHMARK = '<PackageReference Include="BenchmarkDotNet" />';
const CORE_REFERENCE = '<ProjectReference Include="../../libs/Core/Core.csproj" />';
const DEPENDENCY = 'namespace Nested;\n\nstatic class Dependency;\n';
const FRAMEWORKS = ['net10.0', 'net11.0'] as const;

const project = (properties: string, items: string) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net11.0</TargetFramework>${properties}</PropertyGroup><ItemGroup>${items}</ItemGroup></Project>`;

const formatProject = async (workspace: Workspace, files: Parameters<Workspace['write']>[0]) => {
    const graph = await workspace.write(files).graph(plugin);
    const task = { graph, project: 'a' };
    return {
        graph,
        compile: (buildProjectReferences?: boolean) => workspace.execute(buildExecutor, { ...task, target: 'build' }, buildProjectReferences === undefined ? undefined : { buildProjectReferences }).then(Struct.get('result')),
        format: (target: 'check--dotnet' | 'fix') => workspace.execute(formatExecutor, { ...task, target }).then(Struct.get('result')),
        checked: (configuration?: string) => workspace.execute(runExecutor, { ...task, target: 'check--msbuild', configuration }),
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

describe.concurrent('format project', () => {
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

        expect({ untouchedAfterCheck, fixed: fixed.success, checkedAfterFix: checkedAfterFix.success, linked: readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'), nested: readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8') }).toStrictEqual({
            untouchedAfterCheck: unformatted,
            fixed: true,
            checkedAfterFix: true,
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

    it('groups format style runs by compilerDependencies and fails the projects its findings name', async ({ workspace, report, scratch }) => {
        const analyzed = { Clean: 'tools/A', Dirty: 'tools/A', Extra: 'tools/B' };
        const graph = await workspace.write(report(Record.mapEntries(analyzed, (root, name) => [`libs/${name}/${name}.csproj`, { references: [{ root, declared: `libs/${name}/${name}.csproj`, linked: false, copied: false, namedOutput: true }] }]))).graph(plugin);
        const log = join(scratch('dotnet-format-cohorts-'), 'runs.log');
        const dirty = join(workspace.root, 'libs/Dirty/Dirty.csproj');
        const finding = `${join(workspace.root, 'libs/Dirty/Dirty.cs')}(2,1): warning IDE0040: Accessibility modifiers required [${dirty}]`;
        workspace.commands({ dotnet: `[ "$1" = "format" ] || exit 0\nprintf '%s\\n' "$*" >> '${log}'\ncase " $* " in *" libs/Dirty/ "*) printf '%s\\n' '${finding}' >&2; exit 2 ;; esac` });

        const checkGraph = { ...graph, nodes: Record.map(graph.nodes, (node) => ({ ...node, data: { ...node.data, targets: Record.map(node.data.targets ?? {}, (config, name) => (name === 'check--dotnet' ? { ...config, dependsOn: [] } : config)) } })) };
        const results = await workspace.batch(formatExecutor, { graph: checkGraph, projects: ['Clean', 'Dirty', 'Extra'], target: 'check--dotnet' });

        expect({ runs: readFileSync(log, 'utf-8').trim().split('\n').length, outcomes: Record.map(results, Struct.pick(['success', 'terminalOutput'])) }).toStrictEqual({
            runs: 2,
            outcomes: { 'Clean:check--dotnet': { success: true, terminalOutput: '' }, 'Dirty:check--dotnet': { success: false, terminalOutput: finding }, 'Extra:check--dotnet': { success: true, terminalOutput: '' } },
        });
    });

    it('rejects the whole batch when the formatter stops on a signal after naming one project', async ({ workspace, report }) => {
        const graph = await workspace.write(report({ 'Clean/Clean.csproj': {}, 'Dirty/Dirty.csproj': {} })).graph(plugin);
        const finding = `warning IDE0040: Accessibility modifiers required [${join(workspace.root, 'Dirty/Dirty.csproj')}]\n`;
        workspace.commands({ dotnet: `[ "$1" = format ] || exit 0\nprintf '%s' '${finding}' >&2\nkill -TERM $$` });

        await expect(workspace.batch(formatExecutor, { graph, projects: ['Clean', 'Dirty'], target: 'fix' })).rejects.toMatchObject({ reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stderr: finding });
    });
});

describe('test host, benchmark, and affected discovery', () => {
    const affectedSuites = (workspace: Workspace, projectGraph: ProjectGraph) => {
        const nxJson = readNxJson(workspace.root);
        return (file: string) => computeAffectedTasks({ projectGraph, nxJson, targets: ['test', 'test-host'], touchedFiles: calculateFileChanges([file]) }).then(Struct.get('affectedTaskIds'));
    };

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

    it('schedules transitive native assets only for the benchmark that copies the library and skips analyzer assets', async ({ workspace }) => {
        const binding = (name: string, producer: string) => ({
            [`libs/${name}/${name}.csproj`]: project(
                '<_NativeRuntimeIdentifier>linux-x64</_NativeRuntimeIdentifier>',
                `<NativeAsset Include="../../native/${producer}/lib${producer}.so" RuntimeIdentifier="linux-x64" NxImplicitDependency="${producer}" /><NxImplicitDependency Include="${producer}" Configuration="release" ReferenceOutputAssembly="false" Private="false" />`,
            ),
            [`native/${producer}/project.json`]: Formatter.formatJson({ name: producer, targets: { build: { executor: 'nx:noop', configurations: { release: {} } } } }),
        });
        const graph = await workspace
            .write({
                'bench/run/Run.csproj': project('<OutputType>Exe</OutputType>', `${BENCHMARK}${CORE_REFERENCE}`),
                'libs/Core/Core.csproj': project('', '<ProjectReference Include="../Geometry/Geometry.csproj" Private="false" /><ProjectReference Include="../Checks/Checks.csproj" ReferenceOutputAssembly="false" OutputItemType="Analyzer" />'),
                ...binding('Geometry', 'meshes'),
                ...binding('Checks', 'parser'),
            })
            .graph(plugin);
        const producers = (name: string) => Record.values(createTaskGraph(graph, {}, [name], ['build'], undefined, {}).tasks).flatMap(({ target }) => (graph.nodes[target.project]?.data.root.startsWith('native/') === true ? [target] : []));

        expect(producers('Run')).toStrictEqual([{ project: 'meshes', target: 'build', configuration: 'release' }]);
        expect(producers('Core')).toStrictEqual([]);
    });

    it('runs only executable benchmark projects as uncached Release benchmarks', ({ discovered: { graph } }) => {
        const benchmarks = Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['bench'] === undefined ? [] : [{ name, cached: data.targets['bench'].cache === true, target: data.targets['bench'] }]));

        expect(benchmarks).toMatchObject([{ name: 'Run', cached: false, target: { parallelism: false, options: { project: 'bench/run/Run.csproj', configuration: 'Release' } } }]);
    });

    it('selects tests after changes to project references or linked runtime inputs and hashes linked runtime inputs', async ({ workspace }) => {
        const discovered = await workspace.write(DISCOVERY_FILES).graph(plugin);
        const affected = affectedSuites(workspace, discovered);

        await expect(affected('libs/Core/Entry.cs')).resolves.toStrictEqual(new Set(['Cases:test', 'Host:test-host']));
        await expect(affected('shared/fixture.txt')).resolves.toStrictEqual(new Set(['Cases:test']));

        const hash = await workspace.hashed({ graph: discovered, project: 'Cases', target: 'test' });
        const edited = await workspace.write({ 'shared/fixture.txt': 'changed test input' }).graph(plugin);

        await expect(workspace.hashed({ graph: edited, project: 'Cases', target: 'test' })).resolves.not.toBe(hash);
    });

    it('selects uncached foreign suites by source, reference and linked file, keeps test results cleanable and leaves foreign releases and benchmarks without inputs', async ({ workspace, report }) => {
        const foreign = platform === 'darwin' ? { platform: 'Windows', runtime: 'linux-x64' } : { platform: 'macOS', runtime: 'osx-arm64' };
        const graph = await workspace
            .write({
                ...report({
                    'libs/Native/Native.csproj': { packable: true, version: '0.1.0', nativeRuntimes: [foreign.runtime] },
                    'tests/Foreign/Foreign.csproj': { test: true, platforms: [foreign.platform], testResults: '.artifacts/dotnet/test/Foreign' },
                    'tests/Hosted/Hosted.csproj': { test: true, testHost: 'rhino', platforms: [foreign.platform], testInputs: ['shared/fixture.txt'], references: [{ root: 'libs/Native', declared: 'tests/Hosted/Hosted.csproj', linked: true, copied: true, namedOutput: false }] },
                    'bench/ForeignBench/ForeignBench.csproj': { benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: foreign.platform, host: true, arguments: [], suite: '' }] },
                }),
                'tests/Foreign/Suite.cs': 'class Suite;',
                'shared/fixture.txt': 'external test input',
            })
            .graph(plugin);
        const nativeTargets = graph.nodes['Native']?.data.targets ?? {};
        const foreignTargets = graph.nodes['Foreign']?.data.targets ?? {};
        const cleanPatterns = Schema.decodeUnknownOption(Schema.Struct({ patterns: Schema.Array(Schema.String) }))(foreignTargets['clean']?.options).pipe(
            Option.map(Struct.get('patterns')),
            Option.getOrElse(() => []),
        );

        const emptyRows = [nativeTargets['pack'], nativeTargets['nx-release-publish'], graph.nodes['ForeignBench']?.data.targets?.['bench']].map((target) => target?.cache === false && target.inputs?.length === 0);
        const suites = [foreignTargets['test'], graph.nodes['Hosted']?.data.targets?.['test-host']];
        const affected = affectedSuites(workspace, graph);

        expect({ emptyRows, cleanPatterns }).toStrictEqual({ emptyRows: [true, true, true], cleanPatterns: ['.artifacts/dotnet/test/Foreign'] });
        expect(suites.every((target) => target?.cache === false && target.inputs?.every((input) => Predicate.isString(input) || !('runtime' in input || 'externalDependencies' in input || 'dependentTasksOutputFiles' in input)) === true)).toBe(true);
        await expect(affected('tests/Foreign/Suite.cs')).resolves.toStrictEqual(new Set(['Foreign:test']));
        await expect(affected('libs/Native/Native.csproj')).resolves.toStrictEqual(new Set(['Hosted:test-host']));
        await expect(affected('shared/fixture.txt')).resolves.toStrictEqual(new Set(['Hosted:test-host']));
    });
});

describe('clean', () => {
    test.for([
        { place: 'in the workspace', folder: '.cache/roslyn', cleaned: ['.cache/roslyn'] },
        { place: 'outside it', folder: '../roslyn', cleaned: undefined },
    ])('removes with the caches of a solution the compiler cache a caller places $place: $cleaned', async ({ folder, cleaned }, { workspace }) => {
        vi.stubEnv('ROSLYN_CACHE_PATH', join(workspace.root, folder));

        const { nodes } = await workspace.write({ 'Workspace.slnx': '<Solution />\n' }).graph(plugin);

        expect(nodes['Workspace']?.data.targets?.['clean']?.options).toStrictEqual(cleaned === undefined ? undefined : expect.objectContaining({ cachePatterns: cleaned }));
    });
});
