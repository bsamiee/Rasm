import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join, posix, relative, sep } from 'node:path';
import { platform } from 'node:process';
import plugin from '@rasm/nx-dotnet';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, Schema, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

const Properties = Schema.Struct({ MSBuildProjectName: Schema.String, PackageId: Schema.String, OutputType: Schema.String, IsPackable: Schema.String, IsPublishable: Schema.String, IsTestProject: Schema.String, TargetPlatformIdentifier: Schema.String, OutputPath: Schema.String, PublishDir: Schema.String });
const Evaluated = Schema.fromJsonString(Schema.Struct({ properties: Properties, items: Schema.Struct({ ProjectReference: Schema.Struct({ FullPath: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }) }).pipe(Schema.encodeKeys({ properties: 'Properties', items: 'Items' })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const evaluated = (workspace: Workspace, file: string, configuration: string) =>
    Schema.decodeSync(Evaluated)(execFileSync(...workspace.spawned('dotnet', ['msbuild', file, `-p:Configuration=${configuration}`, `-getProperty:${Struct.keys(Properties.fields).join(',')}`, '-getItem:ProjectReference'], { encoding: 'utf-8' })));

const folders = (workspace: Workspace, configuration: string) => {
    const { properties } = evaluated(workspace, 'apps/Tool/Tool.csproj', configuration);
    return new Set([properties.OutputPath, properties.PublishDir].map((folder) => posix.join('apps/Tool', folder.replaceAll('\\', '/')).replace(/\/$/v, '')));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('analyzed', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(FILES).graph(plugin) }))
    .extend('counted', ({ workspace, scratch }) => {
        const folder = scratch('dotnet-counted-');
        const dotnet = execFileSync(...workspace.spawned('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' })).trim();
        const analyses = join(folder, 'analyses.log');
        const batches = join(folder, 'stdin.log');
        workspace.commands({ dotnet: `case "$1" in *MsbuildAnalyzer.dll) echo analyzed >> ${analyses}; body=$(cat); printf '%s\\n---\\n' "$body" >> ${batches}; printf '%s' "$body" | ${dotnet} "$@"; exit $? ;; esac\nexec ${dotnet} "$@"` }, { folder });
        return {
            analyses: () => (existsSync(analyses) ? readFileSync(analyses, 'utf-8').trim().split('\n').length : 0),
            batches: () =>
                existsSync(batches)
                    ? readFileSync(batches, 'utf-8')
                          .split('\n---\n')
                          .filter((chunk) => chunk.length > 0)
                          .map((chunk) => chunk.split('\n').filter((line) => line.length > 0))
                    : [],
        };
    });

describe('MsbuildAnalyzer evaluation of a workspace', () => {
    it.for(PROJECTS)('gives %s the name, projectType, targets, metadata.platforms, bare release tag, and edges MSBuild evaluates it to', (file, { analyzed: { workspace, graph } }) => {
        const { properties, items } = evaluated(workspace, file, 'Debug');
        const name = properties.IsPackable === 'true' ? properties.PackageId : properties.MSBuildProjectName;
        const targets = graph.nodes[name]?.data.targets ?? {};
        const platforms: unknown = graph.nodes[name]?.data.metadata?.['platforms'];

        expect({
            name: graph.nodes[name]?.data.name,
            projectType: graph.nodes[name]?.data.projectType,
            pack: 'pack' in targets,
            test: 'test' in targets,
            verb: Option.map(Schema.decodeUnknownOption(build.options)(targets['build']?.options), ({ command: [verb] }) => verb).pipe(Option.getOrUndefined),
            windows: Array.isArray(platforms) && platforms.includes('win32'),
            tags: graph.nodes[name]?.data.tags ?? [],
            references: new Set((graph.dependencies[name] ?? []).flatMap(({ target }) => [graph.nodes[target]?.data.root ?? target])),
        }).toStrictEqual({
            name,
            projectType: properties.OutputType === 'Exe' || properties.OutputType === 'WinExe' ? 'application' : 'library',
            pack: properties.IsPackable === 'true',
            test: properties.IsTestProject === 'true' && (properties.TargetPlatformIdentifier !== 'Windows' || platform === 'win32'),
            verb: properties.IsPublishable === 'true' ? 'publish' : 'build',
            windows: properties.TargetPlatformIdentifier === 'Windows',
            tags: properties.IsPackable === 'true' ? ['release'] : [],
            references: new Set((items.ProjectReference ?? []).map(({ FullPath }) => posix.dirname(relative(workspace.root, FullPath)))),
        });
    });

    it('declares as build outputs the output and publish folders MSBuild evaluates for each configuration, leaving the intermediate folder to MSBuild as machine state', ({ analyzed: { workspace, graph } }) => {
        const evaluations = [folders(workspace, 'Debug'), folders(workspace, 'Release')];

        expect([new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build' })), new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build', configuration: 'release' }))]).toStrictEqual(evaluations);
    });

    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ analyzed: { graph, workspace } }) => {
        expect([Workspace.unportable(graph), Formatter.formatJson(graph).includes(workspace.root)]).toStrictEqual([[], false]);
    });
});

describe('solution folders', () => {
    it.for([
        { beside: 'the root package.json (even with an unnamed nx section)', files: { 'Workspace.slnx': '<Solution />\n' }, named: '@fixture/root', root: '.' },
        { beside: 'no package.json', files: { 'tools/Tools.sln': '\nMicrosoft Visual Studio Solution File, Format Version 12.00\nGlobal\nEndGlobal\n' }, named: 'Tools', root: 'tools' },
    ])('gives a solution folder with $beside check--dotnet, upgrade, and clean, named as Nx names the project at its root', async ({ files, named, root }, { workspace }) => {
        const graph = await workspace.write({ 'package.json': Formatter.formatJson({ name: '@fixture/root', nx: { targets: {} }, workspaces: ['tools'] }), ...files }).graph(plugin);

        expect(
            Record.map(
                Record.filter(graph.nodes, (node) => node.data.targets?.['upgrade']?.executor === '@rasm/nx:upgrade' && 'check--dotnet' in (node.data.targets ?? {}) && 'clean' in (node.data.targets ?? {})),
                ({ data }) => data.root,
            ),
        ).toStrictEqual({ [named]: root });
    });
});

describe('project references', () => {
    it('preserves direct links, imported links, and imported compiler tools in the graph', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Directory.Build.props':
                    '<Project>\n  <ItemGroup Condition="\'$(MSBuildProjectName)\' == \'App\'">\n    <ProjectReference Include="$(MSBuildThisFileDirectory)libs/Shared/Shared.csproj" />\n    <ProjectReference Include="$(MSBuildThisFileDirectory)tools/Checks/Checks.csproj" ReferenceOutputAssembly="false" OutputItemType="Analyzer" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/App.csproj': project(['../../libs/Core/Core.csproj']),
                'libs/Core/Core.csproj': project([]),
                'libs/Shared/Shared.csproj': project([]),
                'tools/Checks/Checks.csproj': project([]),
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

    it('links an NxImplicitDependency item to the project it names where another project sits in a folder of that name', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/App/App.csproj': project([]).replace('<ItemGroup>', '<ItemGroup>\n    <NxImplicitDependency Include="Core" />'), 'Core/Shell.csproj': project([]), 'libs/Core/Core.csproj': project([]) }).graph(plugin);

        expect(graph.dependencies['App']).toStrictEqual([{ source: 'App', target: 'Core', type: 'implicit' }]);
    });

    it('infers both projects of a ProjectReference cycle with an edge each way', async ({ workspace }) => {
        const graph = await workspace.write({ 'a/a.csproj': project(['../b/b.csproj']), 'b/b.csproj': project(['../a/a.csproj']) }).graph(plugin);

        expect([graph.dependencies['a'], graph.dependencies['b']]).toStrictEqual([[{ source: 'a', target: 'b', type: 'static' }], [{ source: 'b', target: 'a', type: 'static' }]]);
    });
});

describe('locked packages', () => {
    it('adds each package of the lock file as an external node, linked from the project for a direct one and from each package naming it as a dependency', async ({ workspace }) => {
        const lock = {
            version: 2,
            dependencies: {
                'net10.0': {
                    'Serilog.Sinks.File': { type: 'Direct', requested: '[7.0.0, )', resolved: '7.0.0', contentHash: 'c2luaw==', dependencies: { sErIlOg: '4.3.0' } },
                    'Serilog.Sinks.Console': { type: 'Direct', requested: '[6.1.1, )', resolved: '6.1.1', contentHash: 'Y29uc29sZQ==', dependencies: { Serilog: '4.3.0', 'Serilog.Expressions': '5.0.0' } },
                    'Serilog.Expressions': { type: 'Transitive', resolved: '5.0.0', contentHash: 'ZXhwcmVzc2lvbnM=' },
                    Serilog: { type: 'Transitive', resolved: '4.3.0', contentHash: 'c2VyaWxvZw==' },
                },
            },
        };
        const graph = await workspace.write({ 'apps/App/App.csproj': project([]), 'apps/App/packages.lock.json': Formatter.formatJson(lock) }).graph(plugin);

        expect({ serilog: graph.externalNodes?.['nuget:Serilog@4.3.0'], app: new Set(graph.dependencies['App']), file: graph.dependencies['nuget:Serilog.Sinks.File@7.0.0'], console: new Set(graph.dependencies['nuget:Serilog.Sinks.Console@6.1.1']), leaf: graph.dependencies['nuget:Serilog@4.3.0'] ?? [] }).toStrictEqual({
            serilog: { type: 'nuget', name: 'nuget:Serilog@4.3.0', data: { version: '4.3.0', packageName: 'Serilog', hash: 'c2VyaWxvZw==' } },
            app: new Set([
                { source: 'App', target: 'nuget:Serilog.Sinks.File@7.0.0', type: 'implicit' },
                { source: 'App', target: 'nuget:Serilog.Sinks.Console@6.1.1', type: 'implicit' },
            ]),
            file: [{ source: 'nuget:Serilog.Sinks.File@7.0.0', target: 'nuget:Serilog@4.3.0', type: 'static' }],
            console: new Set([
                { source: 'nuget:Serilog.Sinks.Console@6.1.1', target: 'nuget:Serilog@4.3.0', type: 'static' },
                { source: 'nuget:Serilog.Sinks.Console@6.1.1', target: 'nuget:Serilog.Expressions@5.0.0', type: 'static' },
            ]),
            leaf: [],
        });
    });
});

describe('analysis cache', () => {
    it('refuses an absent dotnet instead of selecting no .NET work when the graph is required', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', 'true');
        workspace.commands({}, { folder: scratch('dotnet-required-'), path: '' });

        const graph = workspace.write({ 'apps/App/App.csproj': project([]) }).graph(plugin);

        await expect(graph).rejects.toSatisfy(matchError(/MSBuild: missing \(dotnet\)/v));
    });

    it('honors missed files by evaluating only the modified project instead of unrelated cached projects', async ({ workspace, counted }) => {
        workspace.write({ 'apps/App/App.csproj': project([]), 'libs/Other/Other.csproj': project([]) });
        const before = await workspace.graph(plugin);

        workspace.write({ 'apps/App/App.csproj': project([]).replace('</PropertyGroup>', '  <Description>Updated</Description>\n  </PropertyGroup>') });
        const after = await workspace.graph(plugin);

        expect([Record.keys(before.nodes).toSorted(), Record.keys(after.nodes).toSorted(), counted.analyses(), counted.batches()]).toStrictEqual([['App', 'Other'], ['App', 'Other'], 2, [['apps/App/App.csproj', 'libs/Other/Other.csproj'], ['apps/App/App.csproj']]]);
    });

    it('reuses the analysis when ambient shell environment variables change, and analyzes again once global.json lands', async ({ workspace, counted }) => {
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': project([]) }).graph(plugin);
            return Record.keys(nodes);
        };
        const first = await read();
        vi.stubEnv('UNRELATED_SHELL_NOISE', 'changed');
        const second = await read();
        const reused = counted.analyses();

        workspace.write({ 'global.json': '{}\n' });
        const third = await read();

        expect([[first, second, third], reused, counted.analyses()]).toStrictEqual([[['App'], ['App'], ['App']], 1, 2]);
    });

    it.for([
        { kind: 'Directory.Build.props MSBuild probes for', added: 'apps/Directory.Build.props', text: '<Project />\n' },
        { kind: '.editorconfig no evaluation probes for', added: 'apps/.editorconfig', text: 'root = false\n' },
    ])('analyzes again once $kind lands in a folder above the project, and hashes it in build', async ({ added, text }, { workspace, counted }) => {
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': project([]), 'apps/App/App.cs': 'class App;\n' }).graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        const before = await read();
        await read();

        workspace.write({ [added]: text });
        const after = await read();

        expect([before.includes(`{workspaceRoot}/${added}`), after.includes(`{workspaceRoot}/${added}`), counted.analyses()]).toStrictEqual([false, true, 2]);
    });

    it('reuses the analysis after an edit to an .editorconfig above the project, and re-analyzes once it is removed', async ({ workspace, counted }) => {
        const read = async () => {
            const { nodes } = await workspace.graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        workspace.write({ 'apps/App/App.csproj': project([]), 'apps/App/App.cs': 'class App;\n', 'apps/.editorconfig': 'root = false\n' });
        const before = await read();

        workspace.write({ 'apps/.editorconfig': 'root = false\n\n[*.cs]\nindent_size = 2\n' });
        const afterEdit = await read();
        const afterEditAnalyses = counted.analyses();

        workspace.write({ 'apps/.editorconfig': null });
        const afterRemove = await read();

        expect([before.includes('{workspaceRoot}/apps/.editorconfig'), afterEdit.includes('{workspaceRoot}/apps/.editorconfig'), afterEditAnalyses, afterRemove.includes('{workspaceRoot}/apps/.editorconfig'), counted.analyses()]).toStrictEqual([true, true, 1, false, 2]);
    });

    it('states in the graph an edit to a file the project imports, read on the next graph', async ({ workspace }) => {
        const importing = '<Project Sdk="Microsoft.NET.Sdk">\n  <Import Project="../../build/Common.msbuild" />\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';
        const before = await workspace.write({ 'apps/App/App.csproj': importing, 'build/Common.msbuild': '<Project />\n' }).graph(plugin);

        const after = await workspace.write({ 'build/Common.msbuild': '<Project>\n  <PropertyGroup>\n    <TestHost>rhino</TestHost>\n  </PropertyGroup>\n</Project>\n' }).graph(plugin);

        expect([before.nodes['App']?.data.metadata?.['host'], after.nodes['App']?.data.metadata?.['host']]).toStrictEqual([undefined, 'rhino']);
    });

    it('keeps no analysis MSBuild failed to evaluate, refusing the graph with its error on every read', async ({ workspace, counted }) => {
        workspace.write({ 'apps/App/App.csproj': project([]), 'apps/Bad/Bad.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n' });

        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));
        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));

        expect(counted.analyses()).toBe(2);
    });
});

describe('analyzer process', () => {
    it('infers every project of another ecosystem and no MSBuild project where no folder of PATH holds dotnet, warning once', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        workspace.commands({}, { folder: scratch('dotnet-absent-'), path: '' });
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);

        const graph = await workspace.write({ 'package.json': Formatter.formatJson({ name: '@fixture/root', workspaces: ['tools/*'] }), 'tools/web/package.json': Formatter.formatJson({ name: '@fixture/web' }), 'apps/App/App.csproj': project([]), 'libs/Core/Core.csproj': project([]) }).graph(plugin);

        expect([Record.keys(graph.nodes).toSorted(), logged.mock.calls.filter((call) => call.join(' ').includes('MSBuild: missing (dotnet)')).length]).toStrictEqual([['@fixture/web'], 1]);
    });

    it('refuses an analyzer running past NX_DOTNET_PROJECT_GRAPH_TIMEOUT seconds, naming the variable and no file, as one analysis reads them all', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_PROJECT_GRAPH_TIMEOUT', '1');
        workspace.commands({ dotnet: '[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\nexec /bin/sleep 20' }, { folder: scratch('dotnet-hanging-'), path: '' });

        const graph = workspace.write({ 'apps/App/App.csproj': project([]) }).graph(plugin);

        await expect(graph).rejects.toSatisfy(matchError(/timed out after 1s, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds\)$/v));
        await expect(graph).rejects.toHaveProperty(['cause', 'errors', 0, 'errors', 0, 0], null);
    });

    it('refuses a report it cannot decode, naming the analyzer', async ({ workspace, scratch }) => {
        workspace.commands({ dotnet: '[ "$1" = --version ] && exec /bin/echo 10.0.100\n[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\necho Unhandled exception. System.IO.FileNotFoundException' }, { folder: scratch('dotnet-garbled-'), path: '' });

        await expect(workspace.write({ 'apps/App/App.csproj': project([]) }).graph(plugin)).rejects.toSatisfy(matchError(/MsbuildAnalyzer\.dll: undecodable/v));
    });

    it('infers no MSBuild project where the package ships no analyzer, launching nothing and warning once', async ({ workspace, analyzer, report, onTestFinished }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        vi.resetModules();
        vi.doMock(import('node:url'), async (actual) => {
            const url = await actual();
            return { ...url, fileURLToPath: (at: string | URL) => url.fileURLToPath(at).replace(/(?=[\/\\]dist[\/\\]MsbuildAnalyzer\.dll$)/v, `${sep}absent`) };
        });
        onTestFinished(() => vi.doUnmock('node:url'));
        const { default: unpackaged } = await import('@rasm/nx-dotnet');
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        const launches = join(analyzer.folder, 'launches.log');
        workspace.commands({ dotnet: `echo launched >> ${launches}\nexec /bin/cat ${analyzer.report}` }, { folder: analyzer.folder, path: '' });

        const graph = await workspace.write({ 'Workspace.slnx': '<Solution />\n', 'apps/App/App.csproj': project([]), ...report({ 'apps/App/App.csproj': {} }) }).graph(unpackaged);

        expect([graph.nodes, existsSync(launches), logged.mock.calls.filter((call) => call.join(' ').endsWith('MsbuildAnalyzer.dll)')).length]).toStrictEqual([{}, false, 1]);
    });
});
