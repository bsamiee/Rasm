import { readFileSync, utimesSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Predicate, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, task: Parameters<Workspace['hashed']>[0], set: Readonly<Record<string, string>> = {}) => workspace.hashed(task, workspace.environment(set));

// --- [FIXTURES] ------------------------------------------------------------------------

const catalog = (rows: readonly (readonly [id: string, version: string])[]) => `<Project>\n  <ItemGroup>\n${rows.map(([id, version]) => `    <PackageVersion Include="${id}" Version="${version}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;
const locked = (version: string, contentHash: string) => Formatter.formatJson({ version: 2, dependencies: { 'net10.0': { Serilog: { type: 'Direct', requested: `[${version}, )`, resolved: version, contentHash } } } });
const nugetConfig = (feed: string) => `<configuration><packageSources><clear /><add key="feed" value="${feed}" /></packageSources></configuration>\n`;

// --- [TESTS] ---------------------------------------------------------------------------

describe.concurrent('task hashes', () => {
    test.for(['build', 'test'])('hashes in %s each variable an NxEnvironmentInput item names, and no other', async (target, { workspace, report }) => {
        const graph = await workspace.write(report({ 'libs/Lib/Lib.csproj': { test: true, environment: ['HOST_INSTALLER'] } })).graph(plugin);
        const task = { graph, project: 'Lib', target };
        const sources = [['host_1.exe'], ['host_2.exe'], ['host_1.exe', 'other.exe'], ['host_1.exe']] as const;
        const [first, ...rest] = await Array.fromAsync(sources, ([installer, unrelated]) => hashed(workspace, task, { HOST_INSTALLER: installer, ...(unrelated !== undefined && { OTHER_INSTALLER: unrelated }) }));

        expect(rest.map((value) => value === first)).toStrictEqual([false, true, true]);
    });

    test('hashes a folder an NxExternalPath item names by its entries, whenever they were installed', async ({ workspace, report, scratch }) => {
        const installed = scratch('installed-');
        workspace.write(report({ 'apps/App/App.csproj': { externalPaths: [installed] } }));
        const keyed = async () => hashed(workspace, { graph: await workspace.graph(plugin), project: 'App', target: 'build' });
        const first = await keyed();

        utimesSync(installed, 1, 1);
        const reinstalled = await keyed();
        writeFileSync(join(installed, 'Host.dll'), '');
        const added = await keyed();

        expect([reinstalled === first, added === first]).toStrictEqual([true, false]);
    });

    test.for(['build', 'check--dotnet'])('hashes in %s the version of the SDK dotnet resolves', async (target, { workspace, analyzer, report }) => {
        const graph = await workspace.write(report({ 'libs/Lib/Lib.csproj': {} })).graph(plugin);
        const resolving = (version: string) => {
            writeFileSync(join(analyzer.folder, 'version'), version);
            return hashed(workspace, { graph, project: 'Lib', target });
        };

        const first = await resolving('10.0.100');
        const next = await resolving('11.0.100');
        const again = await resolving('10.0.100');

        expect([first === next, first === again]).toStrictEqual([false, true]);
    });

    test.for([
        { edited: '.globalconfig', text: 'is_global = true\ndotnet_diagnostic.CA1000.severity = none\n', rebuilds: true, retests: false },
        { edited: 'Directory.Build.props', text: '<Project><PropertyGroup><Deterministic>true</Deterministic></PropertyGroup></Project>\n', rebuilds: true, retests: true },
        { edited: 'tests/Tests/Case.cs', text: 'class Case { }\n', rebuilds: true, retests: true },
        { edited: 'libs/Lib/Code.cs', text: 'class Code { }\n', rebuilds: true, retests: false },
        { edited: 'out/Lib/Lib.dll', text: 'lib rebuilt', rebuilds: false, retests: true },
        { edited: 'out/Tests/Tests.dll', text: 'tests rebuilt', rebuilds: false, retests: true },
    ])('hashes in test the binaries the builds wrote and the files loading the test project reads, so editing $edited reruns the build ($rebuilds) and the tests ($retests)', async ({ edited, text, rebuilds, retests }, { workspace, report }) => {
        const before = await workspace
            .write({
                'libs/Lib/Code.cs': 'class Code;\n',
                'tests/Tests/Case.cs': 'class Case;\n',
                'Directory.Build.props': '<Project />\n',
                '.globalconfig': 'is_global = true\n',
                'out/Lib/Lib.dll': 'lib',
                'out/Tests/Tests.dll': 'tests',
                ...report({
                    'libs/Lib/Lib.csproj': { inputs: ['.globalconfig', 'Directory.Build.props'], testInputs: ['Directory.Build.props'], evaluated: { outputs: ['out/Lib'] } },
                    'tests/Tests/Tests.csproj': { test: true, inputs: ['.globalconfig', 'Directory.Build.props'], testInputs: ['Directory.Build.props'], references: [{ root: 'libs/Lib', declared: 'tests/Tests/Tests.csproj', linked: true, copied: true, namedOutput: false }], evaluated: { outputs: ['out/Tests'] } },
                }),
            })
            .graph(plugin);
        const buildHash = await hashed(workspace, { graph: before, project: 'Tests', target: 'build' });
        const testHash = await hashed(workspace, { graph: before, project: 'Tests', target: 'test' });

        const after = await workspace.write({ [edited]: text }).graph(plugin);

        expect([buildHash !== (await hashed(workspace, { graph: after, project: 'Tests', target: 'build' })), testHash !== (await hashed(workspace, { graph: after, project: 'Tests', target: 'test' }))]).toStrictEqual([rebuilds, retests]);
    });

    test.for([
        { edited: 'libs/App/Code.cs', changes: true },
        { edited: 'libs/Other/Code.cs', changes: false },
        { edited: 'libs/App/obj/App.AssemblyInfo.cs', changes: false },
    ])('limits build and check hashes to source inputs after editing $edited', async ({ edited, changes }, { workspace, report }) => {
        const file = 'libs/App/App.csproj';
        const bases = ['libs/App/bin', 'libs/App/obj'];
        const before = await workspace.write({ ...report({ [file]: { bases } }), [edited]: 'class Written;\n' }).graph(plugin);
        const hashes = (graph: typeof before) => Promise.all(['build', 'check--dotnet'].map((target) => hashed(workspace, { graph, project: 'App', target })));
        const prior = await hashes(before);

        const current = await hashes(await workspace.write({ [edited]: 'class Rewritten;\n' }).graph(plugin));

        expect(current.map((hash, index) => hash !== prior[index])).toStrictEqual([changes, changes]);
    });

    test('filters machine dotnet variables, omits platform only on host-independent libraries, and propagates upstream runtime tools to assembling builds', async ({ workspace, report }) => {
        const graph = await workspace
            .write(
                report({
                    'libs/SdkLib/SdkLib.csproj': { portable: true, platforms: ['macOS', 'Windows'], environment: ['DOTNET_HOST_PATH', 'DOTNET_ROOT', 'ROSLYN_CACHE_PATH', 'CUSTOM_FLAG'], runtime: ['usvg --version'] },
                    'libs/NativeLib/NativeLib.csproj': { portable: true, platforms: ['macOS'], nativeRuntimes: ['osx-arm64'] },
                    'libs/CompiledConsumer/CompiledConsumer.csproj': { portable: true, references: [{ root: 'libs/SdkLib', declared: 'libs/CompiledConsumer/CompiledConsumer.csproj', linked: true, copied: false, namedOutput: false }] },
                    'apps/App/App.csproj': { portable: true, publishable: true, references: [{ root: 'libs/SdkLib', declared: 'apps/App/App.csproj', linked: true, copied: true, namedOutput: false }] },
                }),
            )
            .graph(plugin);
        const inputsOf = (name: string, target: string) => graph.nodes[name]?.data.targets?.[target]?.inputs ?? [];
        const isPlatform = (input: unknown) => Predicate.hasProperty(input, 'runtime') && Predicate.isString(input.runtime) && input.runtime.startsWith('echo ');
        const hasPlatform = (inputs: readonly unknown[]) => inputs.some(isPlatform);
        const toolRuntimes = (inputs: readonly unknown[]) => inputs.filter(Predicate.hasProperty('runtime')).filter(Predicate.not(isPlatform));

        expect({
            sdkEnv: inputsOf('SdkLib', 'build').filter(Predicate.hasProperty('env')),
            sdkPlatform: hasPlatform(inputsOf('SdkLib', 'build')),
            sdkCheckPlatform: hasPlatform(inputsOf('SdkLib', 'check--dotnet')),
            nativePlatform: hasPlatform(inputsOf('NativeLib', 'build')),
            appPlatform: hasPlatform(inputsOf('App', 'check--dotnet')),
            compiledRuntime: toolRuntimes(inputsOf('CompiledConsumer', 'build')),
            appRuntime: toolRuntimes(inputsOf('App', 'build')),
        }).toStrictEqual({ sdkEnv: [{ env: 'CUSTOM_FLAG' }], sdkPlatform: false, sdkCheckPlatform: false, nativePlatform: true, appPlatform: true, compiledRuntime: [{ runtime: 'dotnet --version' }], appRuntime: [{ runtime: 'usvg --version' }, { runtime: 'dotnet --version' }] });
    });
});

describe.concurrent('central package versions', () => {
    test.for([
        { reference: '<ProjectReference Include="../../libs/Shared/Shared.csproj" />', lock: 'packages.lock.json', scope: 'direct reference' },
        { reference: `<ProjectReference Include="../../libs/Shared/Shared.csproj" Condition="'$(SolutionName)' == 'First'" />`, lock: 'first.lock.json', scope: 'solution-conditioned reference and lock path' },
    ])('hashes each solution restore only with its members and references, including $scope', async ({ reference, lock }, { workspace, projectFile }) => {
        const lockPath = `libs/Shared/${lock}`;
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/Second/Second.slnx': '<Solution><Project Path="../../apps/Other/Other.csproj" /></Solution>\n',
                'apps/App/App.csproj': projectFile({ items: [reference] }),
                'apps/Other/Other.csproj': projectFile(),
                'libs/Shared/Shared.csproj': projectFile({ properties: [`<NuGetLockFilePath Condition="'$(SolutionName)' == 'First'">${lock}</NuGetLockFilePath>`] }),
                [lockPath]: locked('4.3.0', 'c2VyaWxvZw=='),
            })
            .graph(plugin);
        const hashes = (current: ProjectGraph) => Promise.all(['First', 'Second'].map((solution) => workspace.hashed({ graph: current, project: solution, target: 'restore' })));
        const before = await hashes(graph);

        const after = await hashes(await workspace.write({ [lockPath]: locked('4.3.1', 'bmV4dA==') }).graph(plugin));

        expect(
            Iterator.zip([after, before])
                .map(([next, prev]) => next !== prev)
                .toArray(),
        ).toStrictEqual([true, false]);
    });

    test('hashes restore props, imports, NuGet configs, and solution targets into only the solution restore that reads them', async ({ workspace, projectFile }) => {
        const files = ['apps/App/Directory.Build.props', 'apps/App/restore.xml', 'apps/App/NuGet.Config', 'solutions/First/Directory.Solution.props', 'solutions/First/restore-settings.xml', 'solutions/First/before.First.sln.targets'] as const;
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/Second/Second.slnx': '<Solution><Project Path="../../apps/Other/Other.csproj" /></Solution>\n',
                'apps/App/App.csproj': projectFile(),
                'apps/Other/Other.csproj': projectFile(),
                'apps/App/Directory.Build.props': '<Project><Import Project="restore.xml" /></Project>\n',
                'apps/App/restore.xml': '<Project />\n',
                'apps/App/NuGet.Config': '<configuration><packageSources><clear /></packageSources></configuration>\n',
                'solutions/First/Directory.Solution.props': '<Project><Import Project="restore-settings.xml" /></Project>\n',
                'solutions/First/before.First.sln.targets': '<Project />\n',
                'solutions/First/restore-settings.xml': '<Project />\n',
            })
            .graph(plugin);

        const firstInputs = graph.nodes['First']?.data.targets?.['restore']?.inputs ?? [];
        const secondInputs = graph.nodes['Second']?.data.targets?.['restore']?.inputs ?? [];

        expect(files.map((file) => [firstInputs.includes(`{workspaceRoot}/${file}`), secondInputs.includes(`{workspaceRoot}/${file}`)])).toStrictEqual(files.map(() => [true, false]));
    });

    test('keeps native restore and catalog upgrade inputs scoped to the files each reads', async ({ workspace, projectFile }) => {
        const imported = 'solutions/First/restore-settings.xml';
        const member = 'apps/App/NuGet.Config';
        const solution = 'solutions/First/NuGet.Config';
        const projectPath = 'apps/App/App.csproj';
        const graph = await workspace
            .write({
                'solutions/First/First.slnx': '<Solution><Project Path="../../apps/App/App.csproj" /></Solution>\n',
                'solutions/First/Directory.Solution.props': '<Project><Import Project="restore-settings.xml" /></Project>\n',
                [projectPath]: projectFile(),
                [imported]: '<Project />\n',
                [member]: nugetConfig('https://member.example/v3/index.json'),
                [solution]: nugetConfig('https://solution.example/v3/index.json'),
            })
            .graph(plugin);
        const restoreGraph = join(workspace.root, 'restore-graph.json');
        await workspace.run('dotnet', ['msbuild', 'First.slnx', '-t:GenerateRestoreGraphFile', `-p:RestoreGraphOutputPath=${restoreGraph}`, '-p:RestoreLockedMode=true'], { cwd: join(workspace.root, 'solutions/First') });
        const layout = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ restore: Schema.Struct({ configFilePaths: Schema.Array(Schema.String) }) })) }));
        const decoded = Schema.decodeSync(layout)(readFileSync(restoreGraph, 'utf-8'));
        const configs = decoded.projects[join(workspace.root, projectPath)]?.restore.configFilePaths ?? [];

        expect([configs.includes(join(workspace.root, member)), configs.includes(join(workspace.root, solution))]).toStrictEqual([true, false]);

        const hash = await workspace.hashed({ graph, project: 'First', target: 'restore' });
        const after = await workspace.write({ [solution]: nugetConfig('https://changed.example/v3/index.json') }).graph(plugin);

        await expect(workspace.hashed({ graph: after, project: 'First', target: 'restore' })).resolves.toBe(hash);
        expect(after.nodes['First']?.data.targets?.['upgrade']?.inputs).toContain(`{workspaceRoot}/${solution}`);

        const importedChange = await workspace.write({ [imported]: '<Project><!-- changed --></Project>\n' }).graph(plugin);

        await expect(workspace.hashed({ graph: importedChange, project: 'First', target: 'restore' })).resolves.not.toBe(hash);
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
    ])('reaches version change through lock file only and central file through restore, so editing $edited changes build ($build) and restore ($restore)', async ({ edited, build, restore }, { workspace }) => {
        const before = await workspace
            .write({
                'Directory.Build.props': '<Project>\n  <PropertyGroup>\n    <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>\n  </PropertyGroup>\n</Project>\n',
                'Directory.Packages.props': catalog([['Serilog', '4.3.0']]),
                'Workspace.slnx': '<Solution>\n  <Project Path="apps/App/App.csproj" />\n</Solution>\n',
                'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n    <PackageReference Include="Serilog" />\n  </ItemGroup>\n</Project>\n',
                'apps/App/packages.lock.json': locked('4.3.0', 'c2VyaWxvZw=='),
            })
            .graph(plugin);
        const buildHash = await workspace.hashed({ graph: before, project: 'App', target: 'build' });
        const restoreHash = await workspace.hashed({ graph: before, project: 'Workspace', target: 'restore' });

        const after = await workspace.write(edited).graph(plugin);

        expect([buildHash !== (await workspace.hashed({ graph: after, project: 'App', target: 'build' })), restoreHash !== (await workspace.hashed({ graph: after, project: 'Workspace', target: 'restore' }))]).toStrictEqual([build, restore]);
    });
});
