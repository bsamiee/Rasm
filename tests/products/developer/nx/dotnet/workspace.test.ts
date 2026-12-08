import { execFileSync } from 'node:child_process';
import { posix, relative } from 'node:path';
import { platform } from 'node:process';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { buildDotnet } from '@rasm/nx-dotnet/executors/build';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Option, Record, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { it as base } from '#/analyzer';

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
const Evaluated = Schema.fromJsonString(Schema.Struct({ Properties, Items: Schema.Struct({ ProjectReference: Schema.Struct({ FullPath: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluated = (workspace: Workspace, project: string, configuration: string) =>
    Effect.sync(() => execFileSync(...workspace.spawned('dotnet', ['msbuild', project, `-p:Configuration=${configuration}`, `-getProperty:${Struct.keys(Properties.fields).join(',')}`, '-getItem:ProjectReference'], { encoding: 'utf-8' }))).pipe(Effect.flatMap(Schema.decodeEffect(Evaluated)));

const folders = (workspace: Workspace, configuration: string) => evaluated(workspace, 'apps/Tool/Tool.csproj', configuration).pipe(Effect.map(({ Properties: stated }) => new Set([stated.OutputPath, stated.PublishDir].map((folder) => posix.join('apps/Tool', folder.replaceAll('\\', '/')).replace(/\/$/u, '')))));

const roles = (workspace: Workspace, graph: ProjectGraph) =>
    Effect.forEach(
        PROJECTS,
        Effect.fnUntraced(function* (project) {
            const { Properties: stated, Items: items } = yield* evaluated(workspace, project, 'Debug');
            const name = stated.IsPackable === 'true' ? stated.PackageId : stated.MSBuildProjectName;
            const targets = graph.nodes[name]?.data.targets ?? {};
            const platforms: unknown = graph.nodes[name]?.data.metadata?.['platforms'];
            return {
                expected: {
                    name,
                    projectType: stated.OutputType === 'Exe' || stated.OutputType === 'WinExe' ? 'application' : 'library',
                    pack: stated.IsPackable === 'true',
                    test: stated.IsTestProject === 'true' && (stated.TargetPlatformIdentifier !== 'Windows' || platform === 'win32'),
                    verb: stated.IsPublishable === 'true' ? 'publish' : 'build',
                    windows: stated.TargetPlatformIdentifier === 'Windows',
                    tags: stated.IsPackable === 'true' ? ['release'] : [],
                    references: new Set((items.ProjectReference ?? []).map(({ FullPath }) => posix.dirname(relative(workspace.root, FullPath)))),
                },
                inferred: {
                    name: graph.nodes[name]?.data.name,
                    projectType: graph.nodes[name]?.data.projectType,
                    pack: 'pack' in targets,
                    test: 'test' in targets,
                    verb: Option.map(Schema.decodeUnknownOption(buildDotnet.options)(targets['build']?.options), ({ command: [verb] }) => verb).pipe(Option.getOrUndefined),
                    windows: Array.isArray(platforms) && platforms.includes('win32'),
                    tags: graph.nodes[name]?.data.tags ?? [],
                    references: new Set((graph.dependencies[name] ?? []).flatMap(({ target }) => [graph.nodes[target]?.data.root ?? target])),
                },
            };
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = base.extend('analyzed', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(FILES).graph(plugin) }));

describe('MsbuildAnalyzer evaluation of a workspace', () => {
    it('gives each project the name, projectType, targets, metadata.platforms, bare release tag, and edges MSBuild evaluates it to', async ({ analyzed: { workspace, graph } }) => {
        const compared = await Effect.runPromise(roles(workspace, graph));

        expect(compared.map(({ inferred }) => inferred)).toStrictEqual(compared.map(({ expected }) => expected));
    });

    it('declares as build outputs the output and publish folders MSBuild evaluates for each configuration, leaving the intermediate folder to MSBuild as machine state', async ({ analyzed: { workspace, graph } }) => {
        const evaluations = await Effect.runPromise(Effect.all([folders(workspace, 'Debug'), folders(workspace, 'Release')]));

        expect([new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build' })), new Set(Workspace.outputs({ graph, project: 'Tool', target: 'build', configuration: 'release' }))]).toStrictEqual(evaluations);
    });

    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ analyzed: { graph, workspace } }) => {
        expect([Workspace.unportable(graph), JSON.stringify(graph).includes(workspace.root)]).toStrictEqual([[], false]);
    });
});

describe('solution folders', () => {
    it.for([
        { beside: 'the root package.json (even with an unnamed nx section)', files: { 'Workspace.slnx': '<Solution />\n' }, named: '@fixture/root', root: '.' },
        { beside: 'no package.json', files: { 'tools/Tools.sln': '\nMicrosoft Visual Studio Solution File, Format Version 12.00\nGlobal\nEndGlobal\n' }, named: 'Tools', root: 'tools' },
    ])('gives a solution folder with $beside check--dotnet, upgrade--dotnet, and clean, named as Nx names the project at its root', async ({ files, named, root }, { workspace }) => {
        const graph = await workspace.write({ 'package.json': JSON.stringify({ name: '@fixture/root', nx: { targets: {} }, workspaces: ['tools'] }), ...files }).graph(plugin);

        expect(
            Record.map(
                Record.filter(graph.nodes, (node) => 'upgrade--dotnet' in (node.data.targets ?? {}) && 'check--dotnet' in (node.data.targets ?? {}) && 'clean' in (node.data.targets ?? {})),
                ({ data }) => data.root,
            ),
        ).toStrictEqual({ [named]: root });
    });
});
