import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { normalizePath } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { testDotnet } from '@rasm/nx-dotnet/executors/test';
import { Record } from 'effect';
import { expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../..');
const PROJECT = 'tests/application/application.csproj';
const FIXTURE = {
    'Directory.Build.props': '<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally><RollForward>Major</RollForward></PropertyGroup></Project>',
    'Directory.Build.targets': '<Project />',
    ...Record.fromEntries(['global.json', 'Directory.Packages.props', 'tests/Directory.Build.props', 'tests/Directory.Build.targets'].map((file) => [file, readFileSync(join(ROOT, file), 'utf-8')])),
    [PROJECT]: '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net11.0;net10.0</TargetFrameworks></PropertyGroup><ItemGroup><GlobalPackageReference Remove="@(GlobalPackageReference)" /></ItemGroup></Project>',
    'tests/application/Tests.cs': `using Xunit;
public sealed class Tests {
    [Fact] public void AlwaysRuns() {}
#if NET11_0
    [Fact] public void OnlyInEleven() {}
#endif
    [Fact(Skip = "deliberate failure control")] public void Skipped() {}
    [Fact] public void Warned() => TestContext.Current.AddWarning("deliberate warning control");
}`,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('built', { scope: 'file' }, async ({ fileWorkspace }) => {
    execFileSync(...fileWorkspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
    const graph = await fileWorkspace.graph(plugin);
    return { workspace: fileWorkspace, graph };
});

it.for<{ readonly selected: string; readonly exit: number; readonly printed: unknown }>([
    { selected: '*AlwaysRuns', exit: 0, printed: expect.stringMatching(/succeeded: 2/u) },
    { selected: '*OnlyInEleven', exit: 9, printed: expect.any(String) },
    { selected: '*Skipped', exit: 2, printed: expect.any(String) },
    { selected: '*Warned', exit: 2, printed: expect.any(String) },
])('enforces module policy for $selected, not just the aggregated test count', ({ selected, exit, printed }, { built: { workspace } }) => {
    const { status, stdout } = spawnSync(...workspace.spawned('dotnet', ['test', '--project', PROJECT, '--no-build', '-c', 'Release', '--filter-method', selected, '--', '--minimum-expected-tests', '1'], { encoding: 'utf-8' }));

    expect({ status, stdout }).toStrictEqual({ status: exit, stdout: printed });
});

it('cleans passing run directories on repeated runs while keeping non-empty failing reports outside the test hash', async ({ built: { workspace, graph } }) => {
    const run = (words: readonly string[]) => workspace.execute(testDotnet, { graph, project: 'application', target: 'test', configuration: 'release' }, { __unparsed__: words });
    const reports = () => [...workspace.files()].map(normalizePath).filter((file) => /^tests\/application\/TestResults\/application\.csproj\/Release\/run-[^/]+\//u.test(file));

    const firstRun = await run(['--filter-method', '*AlwaysRuns']);
    const afterFirst = reports();
    const secondRun = await run(['--filter-method', '*AlwaysRuns']);
    const afterSecond = reports();

    expect([firstRun, secondRun, afterFirst, afterSecond]).toStrictEqual([{ success: true }, { success: true }, [], []]);

    await expect(run(['--filter-method', '*Skipped'])).rejects.toThrow(/exited 2/u);

    const failedReports = reports();

    expect(failedReports.length).toBeGreaterThan(0);

    const rerun = await workspace.graph(plugin);
    const withReports = await workspace.hashed({ graph: rerun, project: 'application', target: 'test', configuration: 'release' });
    workspace.remove(...[...workspace.files()].filter((file) => normalizePath(file).startsWith('tests/application/TestResults/')));
    const cleared = await workspace.graph(plugin);

    await expect(workspace.hashed({ graph: cleared, project: 'application', target: 'test', configuration: 'release' })).resolves.toBe(withReports);
});

it('requires a fresh TRX report even when dotnet test exits successfully without running tests', async ({ built: { workspace, graph } }) => {
    const run = (words: readonly string[]) => workspace.execute(testDotnet, { graph, project: 'application', target: 'test', configuration: 'release' }, { __unparsed__: words });

    await expect(run(['--filter-method', '*AlwaysRuns'])).resolves.toStrictEqual({ success: true });
    await expect(run(['--help'])).rejects.toThrow(/completed without a TRX report/u);
});

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ built: { workspace, graph } }) => {
    const words = ['--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(testDotnet, { graph, project: 'application', target: 'test', configuration: 'release' }, { __unparsed__: words })).rejects.toThrow(/exited 9/u);
});

it('preserves the native warning failure in Nx', async ({ built: { workspace, graph } }) => {
    await expect(workspace.execute(testDotnet, { graph, project: 'application', target: 'test', configuration: 'release' }, { __unparsed__: ['--filter-method', '*Warned'] })).rejects.toThrow(/exited 2[\s\S]*FAIL_WARN/u);
});

it.for([
    { syntax: 'framework option', options: ['-f', 'net11.0'] },
    { syntax: 'MSBuild property', options: ['-p:TargetFramework=net11.0'] },
])('requires a report only for the selected $syntax, including hidden filenames', async ({ options }, { built: { workspace, graph } }) => {
    const words = [...options, '--', '--filter-method', '*OnlyInEleven', '--report-trx-filename', '.selected.trx'];

    await expect(workspace.execute(testDotnet, { graph, project: 'application', target: 'test', configuration: 'release' }, { __unparsed__: words })).resolves.toStrictEqual({ success: true });
});
