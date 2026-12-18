import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { normalizePath } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { runTests } from '@rasm/nx-dotnet/executors/test/executor';
import { Record } from 'effect';
import { expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../../..');
const APPLICATION = 'Application.Tests';
const PROJECT_FILE = `${APPLICATION}.csproj`;
const PROJECT = `tests/application/${PROJECT_FILE}`;
const RELEASE_TEST = { project: APPLICATION, target: 'test', configuration: 'release' } as const;
const RESULTS = `tests/application/TestResults/${PROJECT_FILE}`;
const FIXTURE = {
    'Directory.Build.props': `<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>${
        readFileSync(join(ROOT, 'Directory.Build.props'), 'utf-8')
            .match(/<PropertyGroup Label="(?:Rhino SDK|Runtime Lines)">[\s\S]*?<\/PropertyGroup>/gv)
            ?.join('') ?? ''
    }</Project>`,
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
}`,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('built', { scope: 'file' }, async ({ fileWorkspace }) => {
    execFileSync(...fileWorkspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
    const graph = await fileWorkspace.graph(plugin);
    return { workspace: fileWorkspace, graph };
});

it('cleans passing run directories on repeated runs while keeping non-empty failing reports outside the test hash', async ({ built: { workspace, graph } }) => {
    const run = (words: readonly string[]) => workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words });
    const reports = () =>
        workspace
            .files()
            .values()
            .map(normalizePath)
            .filter((file) => file.startsWith(`${RESULTS}/Release/run-`))
            .toArray();

    const firstRun = await run(['--filter-method', '*AlwaysRuns']);
    const afterFirst = reports();
    const secondRun = await run(['--filter-method', '*AlwaysRuns']);
    const afterSecond = reports();

    expect([firstRun, secondRun, afterFirst, afterSecond]).toStrictEqual([{ success: true }, { success: true }, [], []]);

    await expect(run(['--filter-method', '*Skipped'])).rejects.toThrow(/exited 2/v);

    const failedReports = reports();

    expect(failedReports.length).toBeGreaterThan(0);

    const rerun = await workspace.graph(plugin);
    const withReports = await workspace.hashed({ graph: rerun, ...RELEASE_TEST });
    workspace.remove(...reports());
    const cleared = await workspace.graph(plugin);

    await expect(workspace.hashed({ graph: cleared, ...RELEASE_TEST })).resolves.toBe(withReports);
});

it('requires a fresh TRX report even when dotnet test exits successfully without running tests', async ({ built: { workspace, graph } }) => {
    const run = (words: readonly string[]) => workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words });

    await expect(run(['--filter-method', '*AlwaysRuns'])).resolves.toStrictEqual({ success: true });
    await expect(run(['--help'])).rejects.toThrow(/completed without a TRX report/v);
});

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ built: { workspace, graph } }) => {
    const words = ['--', '--filter-method', '*OnlyInEleven'];

    await expect(workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words })).rejects.toThrow(/exited 9/v);
});

it.for([
    { syntax: 'framework option', options: ['-f', 'net11.0'] },
    { syntax: 'MSBuild property', options: ['-p:TargetFramework=net11.0'] },
])('requires a report only for the selected $syntax, including hidden filenames', async ({ options }, { built: { workspace, graph } }) => {
    const words = [...options, '--', '--filter-method', '*OnlyInEleven', '--report-trx-filename', '.selected.trx'];

    await expect(workspace.execute(runTests, { graph, ...RELEASE_TEST }, { __unparsed__: words })).resolves.toStrictEqual({ success: true });
});
