import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { env } from 'node:process';
import type { ProjectGraph } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { taskGraph } from '@rasm/testing/nx';
import { Effect, Option, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { describe, expect, vi } from 'vitest';
import { it } from '#/analyzer';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const locked = (version: string, contentHash: string) => JSON.stringify({ version: 2, dependencies: { 'net10.0': { Serilog: { type: 'Direct', requested: `[${version}, )`, resolved: version, contentHash } } } });

const catalog = (rows: readonly (readonly [id: string, version: string])[]) => `<Project>\n  <ItemGroup>\n${rows.map(([id, version]) => `    <PackageVersion Include="${id}" Version="${version}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const nugetConfig = (feed: string) => `<configuration><packageSources><clear /><add key="feed" value="${feed}" /></packageSources></configuration>\n`;

const hashed = async (root: string, graph: ProjectGraph, id: string) => {
    const [owner = '', target = ''] = id.split(':');
    const tasks = taskGraph(graph, [owner], [target]);
    const task = Option.getOrThrow(Option.fromUndefinedOr(tasks.tasks[id]));
    const { value } = await createTaskHasher(graph, readNxJson(root)).hashTask(task, tasks, env);
    return value;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project references', () => {
    it('records a reference the project file states as static on that file, and one an import states as implicit', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Directory.Build.props': '<Project>\n  <ItemGroup Condition="\'$(MSBuildProjectName)\' == \'App\'">\n    <ProjectReference Include="$(MSBuildThisFileDirectory)libs/Shared/Shared.csproj" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/App.csproj': project(['../../libs/Core/Core.csproj']),
                'libs/Core/Core.csproj': project([]),
                'libs/Shared/Shared.csproj': project([]),
            })
            .graph({ createNodes, createDependencies });

        expect(new Set(graph.dependencies['App'])).toStrictEqual(
            new Set([
                { source: 'App', target: 'Core', type: 'static' },
                { source: 'App', target: 'Shared', type: 'implicit' },
            ]),
        );
    });

    it('infers both projects of a ProjectReference cycle with an edge each way', async ({ workspace }) => {
        const graph = await workspace.write({ 'a/a.csproj': project(['../b/b.csproj']), 'b/b.csproj': project(['../a/a.csproj']) }).graph({ createNodes, createDependencies });

        expect([graph.dependencies['a'], graph.dependencies['b']]).toStrictEqual([[{ source: 'a', target: 'b', type: 'static' }], [{ source: 'b', target: 'a', type: 'static' }]]);
    });
});

describe('locked packages', () => {
    it('adds each package of the lock file as an external node, linked from the project for a direct one and from each package naming it as a dependency', async ({ workspace }) => {
        const lock = {
            version: 2,
            dependencies: {
                'net10.0': {
                    'Serilog.Sinks.File': { type: 'Direct', requested: '[7.0.0, )', resolved: '7.0.0', contentHash: 'c2luaw==', dependencies: { Serilog: '4.3.0' } },
                    'Serilog.Sinks.Console': { type: 'Direct', requested: '[6.1.1, )', resolved: '6.1.1', contentHash: 'Y29uc29sZQ==', dependencies: { Serilog: '4.3.0', 'Serilog.Expressions': '5.0.0' } },
                    'Serilog.Expressions': { type: 'Transitive', resolved: '5.0.0', contentHash: 'ZXhwcmVzc2lvbnM=' },
                    Serilog: { type: 'Transitive', resolved: '4.3.0', contentHash: 'c2VyaWxvZw==' },
                },
            },
        };
        const graph = await workspace.write({ 'apps/App/App.csproj': project([]), 'apps/App/packages.lock.json': JSON.stringify(lock) }).graph({ createNodes, createDependencies });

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
    it.for([
        { reference: '<ProjectReference Include="../../libs/Shared/Shared.csproj" />', lock: 'packages.lock.json', scope: 'a direct reference' },
        { reference: `<ProjectReference Include="../../libs/Shared/Shared.csproj" Condition="'$(SolutionName)' == 'First'" />`, lock: 'first.lock.json', scope: 'a solution-conditioned reference and lock path' },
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
            .graph({ createNodes, createDependencies });
        const hashes = (held: ProjectGraph) => Promise.all(['First', 'Second'].map((solution) => hashed(workspace.root, held, `${solution}:check--dotnet-restore`)));
        const before = await hashes(graph);

        const after = await hashes(await workspace.write({ [lockPath]: locked('4.3.1', 'bmV4dA==') }).graph({ createNodes, createDependencies }));

        expect(after.map((hash, index) => hash !== before[index])).toStrictEqual([true, false]);
    });

    it.for(['apps/App/Directory.Build.props', 'apps/App/restore.xml', 'apps/App/NuGet.Config', 'solutions/First/Directory.Solution.props', 'solutions/First/restore-settings.xml', 'solutions/First/before.First.sln.targets'])('hashes %s into only the solution restore that reads it', async (file, { workspace }) => {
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
            .graph({ createNodes, createDependencies });

        expect(['First', 'Second'].map((solution) => graph.nodes[solution]?.data.targets?.['check--dotnet-restore']?.inputs?.includes(`{workspaceRoot}/${file}`))).toStrictEqual([true, false]);
    });

    it('keeps native restore and catalog upgrade inputs scoped to the files each reads', async ({ workspace }) => {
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
            .graph({ createNodes, createDependencies });
        const restoreGraph = join(workspace.root, 'restore-graph.json');
        execFileSync(...workspace.spawned('dotnet', ['msbuild', 'First.slnx', '-t:GenerateRestoreGraphFile', `-p:RestoreGraphOutputPath=${restoreGraph}`, '-p:RestoreLockedMode=true'], { cwd: join(workspace.root, 'solutions/First') }));
        const layout = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ restore: Schema.Struct({ configFilePaths: Schema.Array(Schema.String) }) })) }));
        const decoded = await Effect.runPromise(Schema.decodeEffect(layout)(readFileSync(restoreGraph, 'utf-8')));
        const configs = decoded.projects[join(workspace.root, projectPath)]?.restore.configFilePaths ?? [];

        expect([configs.includes(join(workspace.root, member)), configs.includes(join(workspace.root, solution))]).toStrictEqual([true, false]);
        const hash = await hashed(workspace.root, graph, 'First:check--dotnet-restore');
        const after = await workspace.write({ [solution]: nugetConfig('https://changed.example/v3/index.json') }).graph({ createNodes, createDependencies });
        await expect(hashed(workspace.root, after, 'First:check--dotnet-restore')).resolves.toBe(hash);
        expect(after.nodes['First']?.data.targets?.['upgrade--dotnet']?.inputs).toContain(`{workspaceRoot}/${solution}`);
        const importedChange = await workspace.write({ [imported]: '<Project><!-- changed --></Project>\n' }).graph({ createNodes, createDependencies });
        await expect(hashed(workspace.root, importedChange, 'First:check--dotnet-restore')).resolves.not.toBe(hash);
    });

    it.for([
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
    ])('reaches a version change through the lock file alone and the central file through the locked restore check, so editing $edited reruns the build ($build) and the check ($restore)', async ({ edited, build, restore }, { workspace }) => {
        const before = await workspace
            .write({
                'Directory.Build.props': '<Project>\n  <PropertyGroup>\n    <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>\n  </PropertyGroup>\n</Project>\n',
                'Directory.Packages.props': catalog([['Serilog', '4.3.0']]),
                'Workspace.slnx': '<Solution>\n  <Project Path="apps/App/App.csproj" />\n</Solution>\n',
                'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n    <PackageReference Include="Serilog" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/packages.lock.json': locked('4.3.0', 'c2VyaWxvZw=='),
            })
            .graph({ createNodes, createDependencies });
        const [built, checked] = [await hashed(workspace.root, before, 'App:build--dotnet'), await hashed(workspace.root, before, 'Workspace:check--dotnet-restore')];

        const after = await workspace.write(edited).graph({ createNodes, createDependencies });

        expect([built !== (await hashed(workspace.root, after, 'App:build--dotnet')), checked !== (await hashed(workspace.root, after, 'Workspace:check--dotnet-restore'))]).toStrictEqual([build, restore]);
    });
});
