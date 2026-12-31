import { existsSync, globSync, readFileSync, rmSync } from 'node:fs';
import { join, posix, relative, sep } from 'node:path';
import process, { execPath } from 'node:process';
import plugin from '@rasm/nx-dotnet';
import { buildExecutor } from '@rasm/nx-dotnet/executors/build/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Properties = Schema.Struct({
    MSBuildProjectName: Schema.String,
    PackageId: Schema.String,
    OutputType: Schema.String,
    IsPackable: Schema.String,
    IsPublishable: Schema.String,
    IsTestProject: Schema.String,
    TargetPlatformIdentifier: Schema.String,
    OutputPath: Schema.String,
    IntermediateOutputPath: Schema.String,
    TargetRefPath: Schema.String,
    PublishDir: Schema.String,
});

const Evaluated = Schema.fromJsonString(Schema.Struct({ properties: Properties, items: Schema.Struct({ ProjectReference: Schema.Struct({ FullPath: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }) }).pipe(Schema.encodeKeys({ properties: 'Properties', items: 'Items' })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluated = async (workspace: Workspace, file: string, configuration: string) => {
    const { stdout } = await workspace.run('dotnet', ['msbuild', file, `-p:Configuration=${configuration}`, `-getProperty:${Struct.keys(Properties.fields).join(',')}`, '-getItem:ProjectReference']);
    return Schema.decodeSync(Evaluated)(stdout);
};

const folders = async (workspace: Workspace, configuration: string) => {
    const file = 'apps/Tool/Tool.csproj';
    const { properties } = await evaluated(workspace, file, configuration);
    return new Set([...Record.values(Struct.pick(properties, ['OutputPath', 'TargetRefPath', 'PublishDir'])), `${properties.IntermediateOutputPath}apphost`].map((path) => posix.normalize(relative(workspace.root, posix.resolve(workspace.root, posix.dirname(file), path.replaceAll('\\', '/')))).replace(/\/$/v, '')));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const PROJECTS = ['libs/Core/Core.csproj', 'apps/Tool/Tool.csproj', 'tests/Core.Tests/Core.Tests.csproj', 'tests/Win.Tests/Win.Tests.csproj'] as const;

const FILES = {
    'Directory.Build.props': '<Project>\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <EnableWindowsTargeting>true</EnableWindowsTargeting>\n  </PropertyGroup>\n</Project>\n',
    'Workspace.slnx': '<Solution>\n  <Project Path="libs/Core/Core.csproj" />\n  <Project Path="apps/Tool/Tool.csproj" />\n  <Project Path="tests/Core.Tests/Core.Tests.csproj" />\n</Solution>\n',
    'libs/Core/Core.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <PackageId>Fixture.Core</PackageId>\n    <Version>1.2.0</Version>\n  </PropertyGroup>\n</Project>\n',
    'apps/Tool/Tool.csproj':
        '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <OutputType>Exe</OutputType>\n    <IsPackable>false</IsPackable>\n    <IsPublishable>true</IsPublishable>\n  </PropertyGroup>\n  <ItemGroup>\n    <ProjectReference Include="../../libs/Core/Core.csproj" />\n  </ItemGroup>\n</Project>\n',
    'tests/Core.Tests/Core.Tests.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <IsTestProject>true</IsTestProject>\n    <IsPackable>false</IsPackable>\n  </PropertyGroup>\n  <ItemGroup>\n    <ProjectReference Include="../../libs/Core/Core.csproj" />\n  </ItemGroup>\n</Project>\n',
    'tests/Win.Tests/Win.Tests.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0-windows</TargetFramework>\n    <IsPublishable>false</IsPublishable>\n    <IsTestProject>true</IsTestProject>\n    <IsPackable>false</IsPackable>\n  </PropertyGroup>\n</Project>\n',
};

const it = test
    .extend('analyzed', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(FILES).graph(plugin) }))
    .extend('localPlugin', ({ workspace, onTestFinished }) => {
        vi.resetModules();
        vi.doMock(import('node:url'), async (actual) => {
            const url = await actual();
            return { ...url, fileURLToPath: (location: string | URL) => url.fileURLToPath(location).replace(/^.*[\/\\](?=MsbuildAnalyzer\.csproj$)/v, `${join(workspace.root, 'analyzer')}${sep}`) };
        });
        onTestFinished(() => vi.doUnmock('node:url'));
        vi.stubEnv('NX_CACHE_DIRECTORY', join(workspace.root, '.cache/nx'));
        return import('@rasm/nx-dotnet').then(Struct.get('default'));
    })
    .extend('batches', ({ workspace, scratch }) => {
        const folder = scratch('dotnet-batches-');
        const log = join(folder, 'analyzed.log');
        const path = process.env['PATH'];
        workspace.commands({ dotnet: `PATH='${path}'\ncase "$1" in *MsbuildAnalyzer.dll) files=$(cat); printf '%s\\n\\n' "$(printf '%s\\n' "$files" | sed '/^$/q')" >> '${log}'; printf '%s' "$files" | dotnet "$@"; exit ;; esac\nexec dotnet "$@"` }, { folder });
        return () =>
            (existsSync(log) ? readFileSync(log, 'utf-8') : '')
                .split('\n\n')
                .filter(String.isNonEmpty)
                .map((files) => files.split('\n'));
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe.concurrent('MsbuildAnalyzer evaluation of a workspace', () => {
    it.for(PROJECTS)('gives %s the name, projectType, targets, metadata.platforms, bare release tag, and edges MSBuild evaluates it to', async (file, { analyzed: { workspace, graph } }) => {
        const { properties, items } = await evaluated(workspace, file, 'Debug');
        const name = properties.IsPackable === 'true' ? properties.PackageId : properties.MSBuildProjectName;
        const targets = graph.nodes[name]?.data.targets ?? {};
        const platforms: unknown = graph.nodes[name]?.data.metadata?.['platforms'];

        expect({
            name: graph.nodes[name]?.data.name,
            projectType: graph.nodes[name]?.data.projectType,
            pack: 'pack' in targets,
            test: 'test' in targets,
            verb: Option.map(Schema.decodeUnknownOption(buildExecutor.options)(targets['build']?.options), ({ command: [, target] }) => target).pipe(Option.getOrUndefined),
            windows: Array.isArray(platforms) && platforms.includes('win32'),
            tags: graph.nodes[name]?.data.tags ?? [],
            references: new Set((graph.dependencies[name] ?? []).flatMap(({ target }) => [graph.nodes[target]?.data.root ?? target])),
        }).toStrictEqual({
            name,
            projectType: properties.OutputType === 'Exe' || properties.OutputType === 'WinExe' ? 'application' : 'library',
            pack: properties.IsPackable === 'true',
            test: properties.IsTestProject === 'true',
            verb: properties.IsPublishable === 'true' ? '-t:Publish' : '-t:Build',
            windows: properties.TargetPlatformIdentifier === 'Windows',
            tags: properties.IsPackable === 'true' ? ['release'] : [],
            references: new Set((items.ProjectReference ?? []).map(({ FullPath }) => posix.dirname(relative(workspace.root, FullPath)))),
        });
    });

    it('declares the output and publish folders, reference assembly and application host MSBuild evaluates per configuration', async ({ analyzed: { workspace, graph } }) => {
        const evaluations = await Promise.all([folders(workspace, 'Debug'), folders(workspace, 'Release')]);

        expect([new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build' })), new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build', configuration: 'release' }))]).toStrictEqual(evaluations);
    });

    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ analyzed: { graph, workspace } }) => {
        expect([Workspace.unportable(graph), Formatter.formatJson(graph).includes(workspace.root)]).toStrictEqual([[], false]);
    });
});

describe('solution folders', () => {
    it.for([
        { beside: 'the root package.json (even with an unnamed nx section)', files: { 'Workspace.slnx': '<Solution />\n' }, projectName: '@fixture/root', root: '.' },
        { beside: 'no package.json', files: { 'tools/Tools.sln': '\nMicrosoft Visual Studio Solution File, Format Version 12.00\nGlobal\nEndGlobal\n' }, projectName: 'Tools', root: 'tools' },
    ])('gives a solution folder with $beside restore and upgrade, named as Nx names the project at its root', async ({ files, projectName, root }, { workspace }) => {
        const graph = await workspace.write({ 'package.json': Formatter.formatJson({ name: '@fixture/root', nx: { targets: {} }, workspaces: ['tools'] }), ...files }).graph(plugin);

        expect(
            Record.map(
                Record.filter(graph.nodes, (node) => node.data.targets?.['upgrade']?.executor === '@rasm/nx:upgrade' && 'restore' in (node.data.targets ?? {})),
                ({ data }) => data.root,
            ),
        ).toStrictEqual({ [projectName]: root });
    });
});

describe.concurrent('project references', () => {
    it('preserves direct links, imported links, and imported compiler tools in the graph', async ({ workspace, projectFile }) => {
        const graph = await workspace
            .write({
                'Directory.Build.props':
                    '<Project>\n  <ItemGroup Condition="\'$(MSBuildProjectName)\' == \'App\'">\n    <ProjectReference Include="$(MSBuildThisFileDirectory)libs/Shared/Shared.csproj" />\n    <ProjectReference Include="$(MSBuildThisFileDirectory)tools/Checks/Checks.csproj" ReferenceOutputAssembly="false" OutputItemType="Analyzer" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/App.csproj': projectFile({ references: ['../../libs/Core/Core.csproj'] }),
                'libs/Core/Core.csproj': projectFile(),
                'libs/Shared/Shared.csproj': projectFile(),
                'tools/Checks/Checks.csproj': projectFile(),
            })
            .graph(plugin);

        expect([new Set(graph.dependencies['App']), graph.nodes['App']?.data.metadata?.['compilerDependencies']]).toStrictEqual([
            new Set([
                { source: 'App', target: 'Core', type: 'static' },
                { source: 'App', target: 'Shared', type: 'implicit' },
                { source: 'App', target: 'Checks', type: 'implicit' },
            ]),
            ['tools/Checks'],
        ]);
    });

    it('links an NxImplicitDependency item to the project it names where another project sits in a folder of that name', async ({ workspace, projectFile }) => {
        const graph = await workspace.write({ 'apps/App/App.csproj': projectFile({ items: ['<NxImplicitDependency Include="Core" />'] }), 'Core/Shell.csproj': projectFile(), 'libs/Core/Core.csproj': projectFile() }).graph(plugin);

        expect(graph.dependencies['App']).toStrictEqual([{ source: 'App', target: 'Core', type: 'implicit' }]);
    });

    it('infers both projects of a ProjectReference cycle with an edge each way', async ({ workspace, projectFile }) => {
        const graph = await workspace.write({ 'a/a.csproj': projectFile({ references: ['../b/b.csproj'] }), 'b/b.csproj': projectFile({ references: ['../a/a.csproj'] }) }).graph(plugin);

        expect([graph.dependencies['a'], graph.dependencies['b']]).toStrictEqual([[{ source: 'a', target: 'b', type: 'static' }], [{ source: 'b', target: 'a', type: 'static' }]]);
    });
});

describe.concurrent('analysis cache', () => {
    it('honors missed files by evaluating only the modified project instead of unrelated cached projects', async ({ workspace, projectFile, batches }) => {
        workspace.write({ 'apps/App/App.csproj': projectFile(), 'libs/Other/Other.csproj': projectFile() });
        const before = await workspace.graph(plugin);

        workspace.write({ 'apps/App/App.csproj': projectFile({ properties: ['<Description>Updated</Description>'] }) });
        const after = await workspace.graph(plugin);

        expect([Record.keys(before.nodes).toSorted(), Record.keys(after.nodes).toSorted(), batches()]).toStrictEqual([
            ['App', 'Other'],
            ['App', 'Other'],
            [['apps/App/App.csproj', 'libs/Other/Other.csproj'], ['apps/App/App.csproj']],
        ]);
    });

    it('evaluates a project others reference alone after an edit to it, and states what the edit changes in each of them', async ({ workspace, projectFile, batches }) => {
        workspace.write({ 'apps/App/App.csproj': projectFile({ references: ['../../libs/Core/Core.csproj'] }), 'libs/Core/Core.csproj': projectFile() });
        const before = await workspace.graph(plugin);

        workspace.write({ 'libs/Core/Core.csproj': projectFile({ items: ['<NxEnvironmentInput Include="HOST_INSTALLER" />'] }) });
        const after = await workspace.graph(plugin);

        expect([before, after].map(({ nodes }) => nodes['App']?.data.targets?.['build']?.inputs?.some((input) => Predicate.hasProperty(input, 'env') && input.env === 'HOST_INSTALLER'))).toStrictEqual([false, true]);
        expect(batches()).toStrictEqual([['apps/App/App.csproj', 'libs/Core/Core.csproj'], ['libs/Core/Core.csproj']]);
    });

    it('reuses the analysis when ambient shell environment variables change, and analyzes again once global.json lands', async ({ workspace, projectFile, batches }) => {
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': projectFile() }).graph(plugin);
            return Record.keys(nodes);
        };
        const first = await read();
        vi.stubEnv('UNRELATED_SHELL_NOISE', 'changed');
        const second = await read();
        const reused = batches().length;

        workspace.write({ 'global.json': '{}\n' });
        const third = await read();

        expect([[first, second, third], reused, batches().length]).toStrictEqual([[['App'], ['App'], ['App']], 1, 2]);
    });

    it.for([
        { added: 'apps/Directory.Build.props', text: '<Project />\n', isInputBefore: false, analyses: 2 },
        { added: 'apps/.editorconfig', text: 'root = false\n', isInputBefore: true, analyses: 1 },
    ])('hashes $added in build once it lands above the project, stated before that ($isInputBefore) and read by $analyses analyses', async ({ added, text, isInputBefore, analyses }, { workspace, projectFile, batches }) => {
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': projectFile(), 'apps/App/App.cs': 'class App;\n' }).graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        const before = await read();
        await read();

        workspace.write({ [added]: text });
        const after = await read();

        expect([before.includes(`{workspaceRoot}/${added}`), after.includes(`{workspaceRoot}/${added}`), batches().length]).toStrictEqual([isInputBefore, true, analyses]);
    });

    it('states in the graph an edit to a file the project imports, read on the next graph', async ({ workspace }) => {
        const importing = '<Project Sdk="Microsoft.NET.Sdk">\n  <Import Project="../../build/Common.msbuild" />\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';
        const before = await workspace.write({ 'apps/App/App.csproj': importing, 'build/Common.msbuild': '<Project />\n' }).graph(plugin);

        const after = await workspace.write({ 'build/Common.msbuild': '<Project>\n  <PropertyGroup>\n    <TestHost>rhino</TestHost>\n  </PropertyGroup>\n</Project>\n' }).graph(plugin);

        expect([before.nodes['App']?.data.metadata?.['host'], after.nodes['App']?.data.metadata?.['host']]).toStrictEqual([undefined, 'rhino']);
    });

    it('keeps no analysis MSBuild failed to evaluate, refusing the graph with its error on every read', async ({ workspace, projectFile, batches }) => {
        workspace.write({ 'apps/App/App.csproj': projectFile(), 'apps/Bad/Bad.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n' });

        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));
        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));

        expect(batches()).toHaveLength(2);
    });
});

describe('analyzer process', () => {
    it('refuses MSBuild projects where no folder of PATH holds dotnet instead of dropping them', async ({ workspace, projectFile, scratch }) => {
        workspace.commands({}, { folder: scratch('dotnet-absent-'), path: '' });

        await expect(workspace.write({ 'package.json': Formatter.formatJson({ name: '@fixture/root', workspaces: ['tools/*'] }), 'tools/web/package.json': Formatter.formatJson({ name: '@fixture/web' }), 'apps/App/App.csproj': projectFile(), 'libs/Core/Core.csproj': projectFile() }).graph(plugin)).rejects.toSatisfy(
            matchError(/MSBuild: missing \(dotnet\)/v),
        );
    });

    it('refuses an analyzer running past NX_DOTNET_PROJECT_GRAPH_TIMEOUT seconds, naming the variable and no file, as one analysis reads them all', async ({ workspace, projectFile, analyzer }) => {
        vi.stubEnv('NX_DOTNET_PROJECT_GRAPH_TIMEOUT', '1');
        analyzer.command(`exec "${execPath}" -e 'setTimeout(() => {}, 20_000)'`);

        const graph = workspace.write({ 'apps/App/App.csproj': projectFile() }).graph(plugin);

        await expect(graph).rejects.toSatisfy(matchError(/timed out after 1s, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds\)$/v));
        await expect(graph).rejects.toHaveProperty(['cause', 'errors', 0, 'errors', 0, 0], null);
    });

    it('refuses a report it cannot decode, naming the analyzer', async ({ workspace, projectFile, analyzer }) => {
        analyzer.command('echo Unhandled exception. System.IO.FileNotFoundException');

        await expect(workspace.write({ 'apps/App/App.csproj': projectFile() }).graph(plugin)).rejects.toSatisfy(matchError(/MsbuildAnalyzer\.dll: undecodable/v));
    });

    it.for([
        { stdout: '', stderr: 'Could not load the SDK', diagnostic: /exited 1: Could not load the SDK$/v },
        { stdout: 'error MSB1009: Project file does not exist.', stderr: 'objc: duplicate class', diagnostic: /exited 1: error MSB1009: Project file does not exist\.$/v },
    ])('reports the analyzer publish failure with $stderr on stderr', async ({ stdout, stderr, diagnostic }, { workspace, analyzer, report, localPlugin }) => {
        analyzer.command(`[ "$1" = publish ] || exit 0\nprintf '%s' '${stdout}'\nprintf '%s' '${stderr}' >&2\nexit 1`);

        await expect(workspace.write(report({ 'analyzer/MsbuildAnalyzer.csproj': {} })).graph(localPlugin)).rejects.toSatisfy(matchError(diagnostic));
    });

    it('restores a missing analyzer and invalidates builds and packs only when its source changes', async ({ workspace, analyzer, report, localPlugin }) => {
        analyzer.command(`case "$1" in
  publish) while [ "$1" != --output ]; do shift; done; mkdir -p "$2"; echo tool > "$2/MsbuildAnalyzer.dll"; echo other > "$2/MsbuildAnalyzer.deps.json" ;;
  *) IFS= read -r line < '${join(workspace.root, analyzer.report)}'; printf '%s\\n' "$line" ;;
esac`);
        const programs = () => globSync('.cache/MsbuildAnalyzer/*/MsbuildAnalyzer.dll', { cwd: workspace.root });
        const files = { 'analyzer/MsbuildAnalyzer.csproj': {}, 'apps/App/App.csproj': { packable: true } };
        const initial = await workspace.write({ ...report(files), 'analyzer/Logger.cs': 'class Logger {}' }).graph(localPlugin);
        const hashes = (graph: typeof initial) => Promise.all(['build', 'pack'].map((target) => workspace.hashed({ graph, project: 'App', target }, workspace.environment())));
        const original = await hashes(initial);
        const before = programs();
        before.forEach((program) => {
            rmSync(join(workspace.root, program));
        });

        const restored = await workspace.write({ ...report({ ...files, 'apps/Tool/Tool.csproj': {} }), 'analyzer/dist/MsbuildAnalyzer.dll': 'tool' }).graph(localPlugin);

        expect({ before: before.length, after: programs(), found: restored.nodes['Tool']?.data.root }).toStrictEqual({ before: 1, after: before, found: 'apps/Tool' });
        await expect(hashes(restored)).resolves.toStrictEqual(original);

        const edited = await workspace.write({ 'analyzer/Logger.cs': 'sealed class Logger {}' }).graph(localPlugin);
        const updated = await hashes(edited);

        expect(updated.map((hash, index) => hash !== original[index])).toStrictEqual([true, true]);
    });

    it('refuses MSBuild projects where the package ships no analyzer, launching nothing', async ({ workspace, analyzer, report, localPlugin }) => {
        const launches = join(analyzer.folder, 'launches.log');
        workspace.commands({ dotnet: `echo launched >> ${launches}` }, { folder: analyzer.folder, path: '' });

        await expect(workspace.write({ 'Workspace.slnx': '<Solution />\n', ...report({ 'apps/App/App.csproj': {} }) }).graph(localPlugin)).rejects.toSatisfy(matchError(/MsbuildAnalyzer\.dll\)/v));
        expect(existsSync(launches)).toBe(false);
    });
});
