import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { Formatter, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const locked = (version: string, contentHash: string) => Formatter.formatJson({ version: 2, dependencies: { 'net10.0': { Serilog: { type: 'Direct', requested: `[${version}, )`, resolved: version, contentHash } } } });

const catalog = (rows: readonly (readonly [id: string, version: string])[]) => `<Project>\n  <ItemGroup>\n${rows.map(([id, version]) => `    <PackageVersion Include="${id}" Version="${version}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const nugetConfig = (feed: string) => `<configuration><packageSources><clear /><add key="feed" value="${feed}" /></packageSources></configuration>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project references', () => {
    test('preserves direct links, imported links, and imported compiler tools in the graph', async ({ workspace }) => {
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

    test('links an NxImplicitDependency item to the project it names where another project sits in a folder of that name', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/App/App.csproj': project([]).replace('<ItemGroup>', '<ItemGroup>\n    <NxImplicitDependency Include="Core" />'), 'Core/Shell.csproj': project([]), 'libs/Core/Core.csproj': project([]) }).graph(plugin);

        expect(graph.dependencies['App']).toStrictEqual([{ source: 'App', target: 'Core', type: 'implicit' }]);
    });

    test('infers both projects of a ProjectReference cycle with an edge each way', async ({ workspace }) => {
        const graph = await workspace.write({ 'a/a.csproj': project(['../b/b.csproj']), 'b/b.csproj': project(['../a/a.csproj']) }).graph(plugin);

        expect([graph.dependencies['a'], graph.dependencies['b']]).toStrictEqual([[{ source: 'a', target: 'b', type: 'static' }], [{ source: 'b', target: 'a', type: 'static' }]]);
    });
});

describe('locked packages', () => {
    test('adds each package of the lock file as an external node, linked from the project for a direct one and from each package naming it as a dependency', async ({ workspace }) => {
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

        expect({
            serilog: graph.externalNodes?.['nuget:Serilog@4.3.0'],
            app: new Set(graph.dependencies['App']),
            file: graph.dependencies['nuget:Serilog.Sinks.File@7.0.0'],
            console: new Set(graph.dependencies['nuget:Serilog.Sinks.Console@6.1.1']),
            leaf: graph.dependencies['nuget:Serilog@4.3.0'] ?? [],
        }).toStrictEqual({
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

describe('central package versions', () => {
    test.for([
        { reference: '<ProjectReference Include="../../libs/Shared/Shared.csproj" />', lock: 'packages.lock.json', scope: 'direct reference' },
        { reference: `<ProjectReference Include="../../libs/Shared/Shared.csproj" Condition="'$(SolutionName)' == 'First'" />`, lock: 'first.lock.json', scope: 'solution-conditioned reference and lock path' },
    ])('hashes each solution restore only with its members and references, including $scope', async ({ reference, lock }, { workspace }) => {
        const lockPath = `libs/Shared/${lock}`;
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/Second/Second.slnx': '<Solution><Project Path="../../apps/Other/Other.csproj" /></Solution>\n',
                'apps/App/App.csproj': project([]).replace('  </ItemGroup>', `    ${reference}\n  </ItemGroup>`),
                'apps/Other/Other.csproj': project([]),
                'libs/Shared/Shared.csproj': project([]).replace('  </PropertyGroup>', `    <NuGetLockFilePath Condition="'$(SolutionName)' == 'First'">${lock}</NuGetLockFilePath>\n  </PropertyGroup>`),
                [lockPath]: locked('4.3.0', 'c2VyaWxvZw=='),
            })
            .graph(plugin);
        const hashes = (held: ProjectGraph) => Promise.all(['First', 'Second'].map((solution) => workspace.hashed({ graph: held, project: solution, target: 'check--dotnet' })));
        const before = await hashes(graph);

        const after = await hashes(await workspace.write({ [lockPath]: locked('4.3.1', 'bmV4dA==') }).graph(plugin));

        expect(
            Iterator.zip([after, before])
                .map(([next, prev]) => next !== prev)
                .toArray(),
        ).toStrictEqual([true, false]);
    });

    test('hashes restore props, imports, NuGet configs, and solution targets into only the solution restore that reads them', async ({ workspace }) => {
        const files = ['apps/App/Directory.Build.props', 'apps/App/restore.xml', 'apps/App/NuGet.Config', 'solutions/First/Directory.Solution.props', 'solutions/First/restore-settings.xml', 'solutions/First/before.First.sln.targets'] as const;
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/Second/Second.slnx': '<Solution><Project Path="../../apps/Other/Other.csproj" /></Solution>\n',
                'apps/App/App.csproj': project([]),
                'apps/Other/Other.csproj': project([]),
                'apps/App/Directory.Build.props': '<Project><Import Project="restore.xml" /></Project>\n',
                'apps/App/restore.xml': '<Project />\n',
                'apps/App/NuGet.Config': '<configuration><packageSources><clear /></packageSources></configuration>\n',
                'solutions/First/Directory.Solution.props': '<Project><Import Project="restore-settings.xml" /></Project>\n',
                'solutions/First/before.First.sln.targets': '<Project />\n',
                'solutions/First/restore-settings.xml': '<Project />\n',
            })
            .graph(plugin);

        const firstInputs = graph.nodes['First']?.data.targets?.['check--dotnet']?.inputs ?? [];
        const secondInputs = graph.nodes['Second']?.data.targets?.['check--dotnet']?.inputs ?? [];

        expect(files.map((file) => [firstInputs.includes(`{workspaceRoot}/${file}`), secondInputs.includes(`{workspaceRoot}/${file}`)])).toStrictEqual(files.map(() => [true, false]));
    });

    test('keeps native restore and catalog upgrade inputs scoped to the files each reads', async ({ workspace }) => {
        const imported = 'solutions/First/restore-settings.xml';
        const member = 'apps/App/NuGet.Config';
        const solution = 'solutions/First/NuGet.Config';
        const projectPath = 'apps/App/App.csproj';
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/First/Directory.Solution.props': '<Project><Import Project="restore-settings.xml" /></Project>\n',
                [projectPath]: project([]),
                [imported]: '<Project />\n',
                [member]: nugetConfig('https://member.example/v3/index.json'),
                [solution]: nugetConfig('https://solution.example/v3/index.json'),
            })
            .graph(plugin);
        const restoreGraph = join(workspace.root, 'restore-graph.json');
        execFileSync(...workspace.spawned('dotnet', ['msbuild', 'First.slnx', '-t:GenerateRestoreGraphFile', `-p:RestoreGraphOutputPath=${restoreGraph}`, '-p:RestoreLockedMode=true'], { cwd: join(workspace.root, 'solutions/First') }));
        const layout = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ restore: Schema.Struct({ configFilePaths: Schema.Array(Schema.String) }) })) }));
        const decoded = Schema.decodeSync(layout)(readFileSync(restoreGraph, 'utf-8'));
        const configs = decoded.projects[join(workspace.root, projectPath)]?.restore.configFilePaths ?? [];

        expect([configs.includes(join(workspace.root, member)), configs.includes(join(workspace.root, solution))]).toStrictEqual([true, false]);

        const hash = await workspace.hashed({ graph, project: 'First', target: 'check--dotnet' });
        const after = await workspace.write({ [solution]: nugetConfig('https://changed.example/v3/index.json') }).graph(plugin);

        await expect(workspace.hashed({ graph: after, project: 'First', target: 'check--dotnet' })).resolves.toBe(hash);
        expect(after.nodes['First']?.data.targets?.['upgrade']?.inputs).toContain(`{workspaceRoot}/${solution}`);

        const importedChange = await workspace.write({ [imported]: '<Project><!-- changed --></Project>\n' }).graph(plugin);

        await expect(workspace.hashed({ graph: importedChange, project: 'First', target: 'check--dotnet' })).resolves.not.toBe(hash);
    });

    test.for([
        {
            edited: {
                'Directory.Packages.props': catalog([
                    ['Serilog', '4.3.0'],
                    ['Unused.Package', '1.0.0'],
                ]),
            },
            build: false,
            restore: true,
        },
        { edited: { 'apps/App/packages.lock.json': locked('4.3.1', 'bmV4dA==') }, build: true, restore: true },
    ])('reaches version change through lock file only and central file through locked restore check, so editing $edited reruns build ($build) and check ($restore)', async ({ edited, build, restore }, { workspace }) => {
        const before = await workspace
            .write({
                'Directory.Build.props': '<Project>\n  <PropertyGroup>\n    <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>\n  </PropertyGroup>\n</Project>\n',
                'Directory.Packages.props': catalog([['Serilog', '4.3.0']]),
                'Workspace.slnx': '<Solution>\n  <Project Path="apps/App/App.csproj" />\n</Solution>\n',
                'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n    <PackageReference Include="Serilog" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/packages.lock.json': locked('4.3.0', 'c2VyaWxvZw=='),
            })
            .graph(plugin);
        const built = await workspace.hashed({ graph: before, project: 'App', target: 'build' });
        const checked = await workspace.hashed({ graph: before, project: 'Workspace', target: 'check--dotnet' });

        const after = await workspace.write(edited).graph(plugin);

        expect([built !== (await workspace.hashed({ graph: after, project: 'App', target: 'build' })), checked !== (await workspace.hashed({ graph: after, project: 'Workspace', target: 'check--dotnet' }))]).toStrictEqual([build, restore]);
    });
});
