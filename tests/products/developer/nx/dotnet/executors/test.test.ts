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
    'Directory.Build.targets': '<Project />',
    ...Record.fromEntries(['global.json', 'NuGet.config', 'Directory.Packages.props', 'tests/Directory.Build.props', 'tests/Directory.Build.targets', 'tests/testconfig.json'].map((file) => [file, readFileSync(join(workspaceRoot, file), 'utf-8')])),
    [PROJECT]: `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><BeforeMicrosoftNETSdkTargets /><TargetFramework /><TargetFrameworks>$(SharedTargetFrameworks)</TargetFrameworks></PropertyGroup><ItemGroup><GlobalPackageReference Remove="@(GlobalPackageReference)" /><Compile Remove="Tool.cs" Condition="'$(TargetFramework)' != '$(ToolTargetFramework)'" /></ItemGroup></Project>`,
    'tests/application/Tests.cs': 'public sealed class Tests { [Xunit.Fact] public void AlwaysRuns() {} }',
    'tests/application/Tool.cs': 'public sealed class Tool { [Xunit.Fact] public void OnlyInTool() {} }',
};

const it = test.extend('releaseBuild', { scope: 'file' }, async ({ fileWorkspace, frameworks }) => {
    const { stdout } = await fileWorkspace.write({ ...FIXTURE, 'Directory.Build.props': frameworks }).run('dotnet', ['msbuild', PROJECT, '-restore', '-target:Build', '-p:Configuration=Release', '-getProperty:ToolTargetFramework']);
    const graph = await fileWorkspace.graph(plugin);
    return { framework: stdout.trim(), run: (...options: readonly string[]) => fileWorkspace.execute(testExecutor, { graph, ...RELEASE_TEST }, { seed: 1, __unparsed__: [...options, '--', '--filter-method', '*OnlyInTool'] }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ releaseBuild: { run } }) => {
    await expect(run()).rejects.toThrow(/exited 9/v);
});

it('runs only the framework selected by -f', async ({ releaseBuild: { run, framework } }) => {
    await expect(run('-f', framework)).resolves.toStrictEqual({ success: true });
});

it('runs only the framework selected by the MSBuild property', async ({ releaseBuild: { run, framework } }) => {
    await expect(run(`-p:TargetFramework=${framework}`)).resolves.toStrictEqual({ success: true });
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
