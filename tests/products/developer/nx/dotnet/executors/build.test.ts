import { execFileSync } from 'node:child_process';
import plugin from '@rasm/nx-dotnet';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { Array, Result } from 'effect';
import { expect } from 'vitest';
import { test } from '#/analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (stated: string, references: readonly string[] = []) =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n${stated}  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference.replaceAll('&', '&amp;').replaceAll("'", '&apos;')}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

test('builds project in configuration its reference in folder holding XML punctuation lacks, writing build within declared outputs of both, intermediate folders only outside them, and reference in its own default', async ({ workspace }) => {
    const folder = "libs/Core & Kit's";
    const graph = await workspace
        .write({
            [`${folder}/Core.csproj`]: project(''),
            [`${folder}/Shapes.cs`]: 'namespace Core;\n\npublic static class Shapes;\n',
            'apps/App/App.csproj': project('    <Configurations>Debug;Release;Interface</Configurations>\n', [`../../${folder}/Core.csproj`]),
            'apps/App/Views.cs': 'namespace App;\n\npublic static class Views;\n',
        })
        .graph(plugin);
    execFileSync(...workspace.spawned('dotnet', ['restore', 'apps/App/App.csproj'], { stdio: 'ignore' }));
    const before = workspace.files();

    const { success } = await workspace.execute(build, { graph, project: 'App', target: 'build', configuration: 'interface' });

    const declared = workspace.cached({ graph, project: 'App', target: 'build', configuration: 'interface' }).union(workspace.cached({ graph, project: 'Core', target: 'build' }));
    const written = [...workspace.files().difference(before)];
    const [inside, outside] = Array.partition(written, (file) => (declared.has(file) ? Result.succeed(file) : Result.fail(file)));

    expect({ success, inside: new Set(inside.map((file) => file.split('/').slice(0, 4).join('/'))), outside: new Set(outside.map((file) => file.split('/').slice(0, 4).join('/'))) }).toStrictEqual({
        success: true,
        inside: new Set(['apps/App/bin/Interface', `${folder}/bin/Debug`]),
        outside: new Set(['apps/App/obj/Interface', `${folder}/obj/Debug`]),
    });
});

test('builds a reference in the configuration it shares with a project whose default configuration it lacks', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'libs/Core/Core.csproj': project('    <Configurations>Debug;Release;Staging</Configurations>\n'),
            'libs/Core/Shapes.cs': 'namespace Core;\n\npublic static class Shapes;\n',
            'apps/App/App.csproj': project('    <Configurations>Interface;Staging</Configurations>\n    <Configuration>Interface</Configuration>\n', ['../../libs/Core/Core.csproj']),
            'apps/App/Views.cs': 'namespace App;\n\npublic static class Views;\n',
        })
        .graph(plugin);
    execFileSync(...workspace.spawned('dotnet', ['restore', 'apps/App/App.csproj'], { stdio: 'ignore' }));
    const before = workspace.files();

    const { success } = await workspace.execute(build, { graph, project: 'App', target: 'build', configuration: 'staging' });

    const built = workspace
        .files()
        .difference(before)
        .values()
        .filter((file) => file.includes('/bin/'))
        .map((file) => file.split('/').slice(0, 4).join('/'));

    expect({ success, built: new Set(built) }).toStrictEqual({ success: true, built: new Set(['apps/App/bin/Staging', 'libs/Core/bin/Staging']) });
});

test.for([
    { verb: 'publish', stated: '    <OutputType>Exe</OutputType>\n    <IsPublishable>true</IsPublishable>\n    <PublishDir>$(MSBuildProjectDirectory)/dist/</PublishDir>\n', source: 'return 0;\n', target: 'build', written: /^apps\/Tool\/dist\/Tool\.dll$/v },
    { verb: 'pack', stated: '    <IsPackable>true</IsPackable>\n    <Version>1.2.0</Version>\n', source: 'namespace Tool;\n\npublic static class Marker;\n', target: 'pack', written: /^apps\/Tool\/bin\/Debug\/Tool\.1\.2\.0\.nupkg$/v },
])('writes what dotnet $verb produces within the outputs $target declares', async ({ stated, source, target, written }, { workspace }) => {
    const graph = await workspace.write({ 'apps/Tool/Tool.csproj': project(stated), 'apps/Tool/Tool.cs': source }).graph(plugin);
    execFileSync(...workspace.spawned('dotnet', ['build', 'apps/Tool/Tool.csproj', '--configuration', 'Debug'], { stdio: 'ignore' }));
    const before = workspace.files();

    const { success } = await workspace.execute(build, { graph, project: 'Tool', target });

    const produced = [...workspace.files().difference(before)].filter((file) => written.test(file));

    expect({ success, produced: produced.length, cached: produced.filter((file) => workspace.cached({ graph, project: 'Tool', target }).has(file)).length }).toStrictEqual({ success: true, produced: 1, cached: 1 });
});
