import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { normalizePath } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { testDotnet } from '@rasm/nx-dotnet/executors/test';
import { expect } from 'vitest';
import { it as base } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../..');
const PROJECT = 'tests/application/application.csproj';
const APP = '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net11.0;net10.0</TargetFrameworks></PropertyGroup><ItemGroup><GlobalPackageReference Remove="@(GlobalPackageReference)" /></ItemGroup></Project>';
const FIXTURE = {
    'Directory.Build.props': '<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally><RollForward>Major</RollForward></PropertyGroup></Project>',
    'Directory.Build.targets': '<Project />',
    ...Object.fromEntries(['global.json', 'Directory.Packages.props', 'tests/Directory.Build.props', 'tests/Directory.Build.targets'].map((file) => [file, readFileSync(join(ROOT, file), 'utf-8')])),
    [PROJECT]: APP,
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

const it = base.extend('built', { scope: 'file' }, async ({ fileWorkspace }) => {
    execFileSync(...fileWorkspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
    const graph = await fileWorkspace.graph(plugin);
    return { workspace: fileWorkspace, graph };
});

it.for([
    { selected: '*AlwaysRuns', exit: 0 },
    { selected: '*OnlyInEleven', exit: 9 },
    { selected: '*Skipped', exit: 2 },
    { selected: '*Warned', exit: 2 },
])('enforces module policy for $selected, not just the aggregated test count', ({ selected, exit }, { built: { workspace } }) => {
    const run = () => execFileSync(...workspace.spawned('dotnet', ['test', '--project', PROJECT, '--no-build', '-c', 'Release', '--filter-method', selected, '--', '--minimum-expected-tests', '1'], { stdio: 'pipe' }));
    if (exit === 0) {
        expect(run().toString()).toMatch(/succeeded: 2/u);
    } else {
        expect(run).toThrow(expect.objectContaining({ status: exit }));
    }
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
