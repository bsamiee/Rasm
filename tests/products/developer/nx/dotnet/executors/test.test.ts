import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { runTests } from '@rasm/nx-dotnet/executors/test/executor';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../../..');
const APPLICATION = 'Application.Tests';
const PROJECT_FILE = `${APPLICATION}.csproj`;
const PROJECT = `tests/application/${PROJECT_FILE}`;
const STUB_PROJECT = 'tests/application/application.csproj';
const RELEASE_TEST = { project: APPLICATION, target: 'test', configuration: 'release' } as const;
const STUB_GRAPH: ProjectGraph = {
    nodes: {
        application: {
            name: 'application',
            type: 'lib',
            data: {
                root: 'tests/application',
                targets: {
                    test: {
                        executor: '@rasm/nx-dotnet:test',
                        options: { project: STUB_PROJECT, configuration: 'Debug', resultsDirectory: 'tests/application/TestResults/application.csproj/Debug' },
                        configurations: { release: { configuration: 'Release', resultsDirectory: 'tests/application/TestResults/application.csproj/Release' } },
                    },
                },
            },
        },
    },
    dependencies: {},
};
const FIXTURE = {
    'Directory.Build.props': `<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>${
        readFileSync(join(ROOT, 'Directory.Build.props'), 'utf-8')
            .match(/<PropertyGroup Label="(?:Rhino SDK|Runtime Lines)">[\s\S]*?<\/PropertyGroup>/gv)
            ?.join('') ?? ''
    }</Project>`,
    'Directory.Build.targets': '<Project />',
    ...Record.fromEntries(['global.json', 'Directory.Packages.props', 'tests/Directory.Build.props', 'tests/Directory.Build.targets', 'tests/testconfig.json'].map((file) => [file, readFileSync(join(ROOT, file), 'utf-8')])),
    [PROJECT]: '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net11.0;net10.0</TargetFrameworks></PropertyGroup><ItemGroup><GlobalPackageReference Remove="@(GlobalPackageReference)" /></ItemGroup></Project>',
    'tests/application/Tests.cs': `using Xunit;
public sealed class Tests {
    [Fact] public void AlwaysRuns() {}
#if NET11_0
    [Fact] public void OnlyInEleven() {}
#endif
}`,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('built', { scope: 'file' }, async ({ fileWorkspace }) => {
        execFileSync(...fileWorkspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
        const graph = await fileWorkspace.graph(plugin);
        return { workspace: fileWorkspace, graph };
    })
    .extend('stubbed', ({ workspace }) => workspace.write({ [STUB_PROJECT]: '<Project Sdk="Microsoft.NET.Sdk" />' }));

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ built: { workspace, graph } }) => {
    const words = ['--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words })).rejects.toThrow(/exited 9/v);
});

it.for([
    { syntax: 'framework option', options: ['-f', 'net11.0'] },
    { syntax: 'MSBuild property', options: ['-p:TargetFramework=net11.0'] },
])('runs only the selected $syntax', async ({ options }, { built: { workspace, graph } }) => {
    const words = [...options, '--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words })).resolves.toStrictEqual({ success: true });
});

describe('build prerequisites', () => {
    it('runs only dotnet test after Nx has scheduled the build', async ({ stubbed, scratch }) => {
        const folder = scratch('dotnet-skip-restore-');
        const log = join(folder, 'verbs.log');
        stubbed.commands({ dotnet: `echo "$1" >> '${log}'` }, { folder });

        await expect(stubbed.execute(runTests, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['test']);
    });
});
