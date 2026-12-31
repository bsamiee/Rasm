import { readFileSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { testExecutor } from '@rasm/nx-dotnet/executors/test/executor';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [FIXTURES] ------------------------------------------------------------------------

const RELEASE_TEST = { project: 'Application.Tests', target: 'test', configuration: 'release' };
const PROJECT = join('tests', 'application', `${RELEASE_TEST.project}.csproj`);

const FIXTURE = {
    'Directory.Build.props': `<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>${readFileSync(join(workspaceRoot, 'Directory.Build.props'), 'utf-8')
        .split(/(?=<PropertyGroup\b)|(?<=<\/PropertyGroup>)/v)
        .filter((group) => group.includes('<DotNetRuntimeVersion>'))
        .join('')}</Project>`,
    'Directory.Build.targets': '<Project />',
    ...Record.fromEntries(['global.json', 'Directory.Packages.props', 'tests/Directory.Build.props', 'tests/Directory.Build.targets', 'tests/testconfig.json'].map((file) => [file, readFileSync(join(workspaceRoot, file), 'utf-8')])),
    [PROJECT]: '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><BeforeMicrosoftNETSdkTargets /><TargetFramework /><TargetFrameworks>net11.0;net10.0</TargetFrameworks></PropertyGroup><ItemGroup><GlobalPackageReference Remove="@(GlobalPackageReference)" /></ItemGroup></Project>',
    'tests/application/Tests.cs': `using Xunit;
public sealed class Tests {
    [Fact] public void AlwaysRuns() {}
#if NET11_0
    [Fact] public void OnlyInEleven() {}
#endif
}`,
};

const it = test.extend('releaseBuild', { scope: 'file' }, async ({ fileWorkspace }) => {
    await fileWorkspace.write(FIXTURE).run('dotnet', ['msbuild', PROJECT, '-restore', '-p:Configuration=Release']);
    return { workspace: fileWorkspace, graph: await fileWorkspace.graph(plugin) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ releaseBuild: { workspace, graph } }) => {
    const words = ['--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(testExecutor, { graph, ...RELEASE_TEST }, { seed: 1, __unparsed__: words })).rejects.toThrow(/exited 9/v);
});

it.for([
    { syntax: 'framework option', options: ['-f', 'net11.0'] },
    { syntax: 'MSBuild property', options: ['-p:TargetFramework=net11.0'] },
])('runs only the selected $syntax', async ({ options }, { releaseBuild: { workspace, graph } }) => {
    const words = [...options, '--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(testExecutor, { graph, ...RELEASE_TEST }, { seed: 1, __unparsed__: words })).resolves.toStrictEqual({ success: true });
});

describe('build prerequisites', () => {
    it('restores again only once a file the restore reads changed or its assets file is gone, and runs dotnet test without rebuilding after Nx has scheduled the build', async ({ workspace, report, scratch }) => {
        const graph = await workspace.write(report({ [PROJECT]: { test: true, declared: [{ configuration: 'Release', outputs: [], documents: [], packed: '', platforms: [] }] } })).graph(plugin);
        const folder = scratch('dotnet-skip-restore-');
        const log = join(folder, 'verbs.log');
        const assets = join(workspace.root, 'tests/application/obj/project.assets.json');
        workspace.commands({ dotnet: `case "$1" in --version) echo 10.0.100; exit ;; --list-sdks) exit ;; restore) mkdir -p '${dirname(assets)}'; echo '{}' > '${assets}' ;; esac\necho "$1" >> '${log}'` }, { folder });
        const verbs = async () => {
            await workspace.execute(testExecutor, { graph, ...RELEASE_TEST }, { seed: 1 });
            return readFileSync(log, 'utf-8').trim().split('\n');
        };
        await verbs();

        await expect(verbs()).resolves.toStrictEqual(['restore', 'test', 'test']);

        workspace.write({ [PROJECT]: '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup /></Project>\n' });

        await expect(verbs()).resolves.toStrictEqual(['restore', 'test', 'test', 'restore', 'test']);

        rmSync(assets);

        await expect(verbs()).resolves.toStrictEqual(['restore', 'test', 'test', 'restore', 'test', 'restore', 'test']);
    });
});
