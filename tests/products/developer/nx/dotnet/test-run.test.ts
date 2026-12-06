import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { execute } from '@rasm/nx-dotnet/executors/test';
import { prependPath, type Workspace } from '@rasm/testing/nx';
import { Function } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { expect, vi } from 'vitest';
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
const TEST_ID = 'be2d8677-bba3-4c7f-89c4-b1b509202f4f';
const EXECUTION_ID = '15b76cf3-910e-434b-80bc-f63011397fa8';
const IDS = `testId="${TEST_ID}" executionId="${EXECUTION_ID}"`;
const PASSED = `<UnitTestResult ${IDS} outcome="Passed" />`;
const COUNTERS = 'total="1" executed="1" passed="1" failed="0" error="0" timeout="0" aborted="0" inconclusive="0" passedButRunAborted="0" notRunnable="0" notExecuted="0" disconnected="0" warning="0" completed="0" inProgress="0" pending="0"';

// --- [OPERATIONS] ----------------------------------------------------------------------

const build = Function.memoize((workspace: Workspace) => {
    execFileSync(...workspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
    return workspace;
});
const project = (properties: string, items: string) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net11.0</TargetFramework>${properties}</PropertyGroup><ItemGroup>${items}</ItemGroup></Project>`;
const trx = (results: string, counters: string, outcome = 'Completed', info = '') =>
    `<TestRun xmlns="http://microsoft.com/schemas/VisualStudio/TeamTest/2010" id="714ca03d-b2d2-4572-a9e1-45ca2dec0726"><Results>${results}</Results><TestDefinitions><UnitTest id="${TEST_ID}"><Execution id="${EXECUTION_ID}" /></UnitTest></TestDefinitions><TestEntries><TestEntry ${IDS} /></TestEntries><ResultSummary outcome="${outcome}"><Counters ${counters} />${info}</ResultSummary></TestRun>`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = base
    .extend('built', ({ fileWorkspace }) => build(fileWorkspace))
    .extend('discovered', ({ workspace }) => {
        const benchmark = '<PackageReference Include="BenchmarkDotNet" />';
        return workspace
            .write({
                'tests/host/Host.csproj': project('<IsTestProject>true</IsTestProject>', '<NxTag Include="host:metal" /><ProjectReference Include="../../libs/Core/Core.csproj" />'),
                'tests/cases/Cases.csproj': project('<IsTestProject>true</IsTestProject>', '<ProjectReference Include="../../libs/Core/Core.csproj" /><Content Include="../../shared/fixture.txt" Link="fixture.txt" />'),
                'shared/fixture.txt': 'external test input',
                'libs/Core/Core.csproj': project('', ''),
                'libs/Core/Entry.cs': 'internal sealed class Entry;',
                'bench/run/Run.csproj': project('<OutputType>Exe</OutputType>', benchmark),
                'bench/library/Library.csproj': project('', benchmark),
                'apps/tool/Tool.csproj': project('<OutputType>Exe</OutputType>', ''),
            })
            .graph({ createNodes, createDependencies });
    });

it.for([
    { selected: '*AlwaysRuns', exit: 0 },
    { selected: '*OnlyInEleven', exit: 9 },
    { selected: '*Skipped', exit: 2 },
    { selected: '*Warned', exit: 2 },
])('enforces module policy for $selected, not just the aggregated test count', ({ selected, exit }, { built }) => {
    const run = () => execFileSync(...built.spawned('dotnet', ['test', '--project', PROJECT, '--no-build', '-c', 'Release', '--filter-method', selected, '--', '--minimum-expected-tests', '1'], { stdio: 'pipe' }));
    if (exit === 0) {
        expect(run().toString()).toMatch(/succeeded: 2/u);
    } else {
        expect(run).toThrow(expect.objectContaining({ status: exit }));
    }
});

it('keeps both framework reports for each repeated Nx test run, apart from the build outputs', async ({ built }) => {
    const graph = await built.graph({ createNodes, createDependencies });
    const run = () => built.execute(execute, graph, 'application', 'test--dotnet', 'release', { __unparsed__: ['--filter-method', '*AlwaysRuns'] });
    const reports = () => [...built.files()].map(normalizePath).filter((file) => /^tests\/application\/TestResults\/application\.csproj\/Release\/run-[^/]+\/application\/[^/]+\/[^/]+\.trx$/u.test(file));

    const firstRun = await run();
    const first = reports();
    const secondRun = await run();
    const both = reports();

    expect([firstRun, secondRun]).toStrictEqual([{ success: true }, { success: true }]);
    expect([first.length, both.length]).toStrictEqual([2, 4]);
    expect(both).toStrictEqual(expect.arrayContaining(first));
    expect(new Set(both.map((file) => file.split('/').at(-2)?.split('_')[0]))).toStrictEqual(new Set(['net10.0', 'net11.0']));

    const rerun = await built.graph({ createNodes, createDependencies });
    const withReports = await built.hashed(rerun, 'application', 'test--dotnet', 'release');
    built.remove(...[...built.files()].filter((file) => normalizePath(file).startsWith('tests/application/TestResults/')));
    const cleared = await built.graph({ createNodes, createDependencies });

    await expect(built.hashed(cleared, 'application', 'test--dotnet', 'release')).resolves.toBe(withReports);
});

it('requires a fresh TRX report even when dotnet test exits successfully without running tests', async ({ built }) => {
    const graph = await built.graph({ createNodes, createDependencies });
    const run = (words: readonly string[]) => built.execute(execute, graph, 'application', 'test--dotnet', 'release', { __unparsed__: words });

    await expect(run(['--filter-method', '*AlwaysRuns'])).resolves.toStrictEqual({ success: true });
    await expect(run(['--help'])).rejects.toThrow(/completed without a TRX report/u);
});

it('enforces the minimum in each MTP module when forwarding module arguments', async ({ built }) => {
    const graph = await built.graph({ createNodes, createDependencies });
    const words = ['--', '--filter-method', '*OnlyInEleven'];

    await expect(built.execute(execute, graph, 'application', 'test--dotnet', 'release', { __unparsed__: words })).rejects.toThrow(/exited 9/u);
});

it('preserves the native warning failure in Nx', async ({ built }) => {
    const graph = await built.graph({ createNodes, createDependencies });

    await expect(built.execute(execute, graph, 'application', 'test--dotnet', 'release', { __unparsed__: ['--filter-method', '*Warned'] })).rejects.toThrow(/exited 2[\s\S]*FAIL_WARN/u);
});

it.for([
    { case: 'plain text', report: 'runner did not produce XML', error: /XML/u },
    { case: 'an empty report', report: '', error: /nonempty TRX/u },
    { case: 'mismatched XML', report: trx(PASSED, COUNTERS).replace('</Results>', '</Other>'), error: /XML/u },
    { case: 'an invalid XML character reference', report: trx(PASSED.replace('outcome=', 'testName="&#0;" outcome='), COUNTERS), error: /XML/u },
    { case: 'no tests', report: trx('', COUNTERS.replaceAll('="1"', '="0"')), error: /no tests/u },
    { case: 'an incomplete report', report: trx('', COUNTERS), error: /1 passed.*0 results/u },
    { case: 'an unlisted execution', report: trx(PASSED, COUNTERS).replace(`<TestEntry ${IDS} />`, ''), error: /definitions and entries/u },
    { case: 'duplicate executions', report: trx(PASSED.repeat(2), COUNTERS.replaceAll('="1"', '="2"')), error: /definitions and entries/u },
    { case: 'a skipped test', report: trx(PASSED.replace('Passed', 'NotExecuted'), COUNTERS), error: /NotExecuted/u },
    { case: 'a warning', report: trx(PASSED, COUNTERS, 'Completed', '<RunInfos><RunInfo outcome="Warning"><Text>adapter warning</Text></RunInfo></RunInfos>'), error: /adapter warning/u },
    { case: 'a missing warning counter', report: trx(PASSED, COUNTERS.replace('warning="0"', '')), error: /warning=missing/u },
    { case: 'an aborted run', report: trx(PASSED, COUNTERS, 'Aborted'), error: /Aborted/u },
    { case: 'one missing framework report', report: undefined, error: /net11\.0/u },
    { case: 'a report in another project’s folder', report: trx(PASSED, COUNTERS), projectName: 'different-project', error: /net11\.0/u },
])('rejects $case after a successful process and a valid sibling report', async ({ report, projectName = 'application', error }, { built }) => {
    const graph = await built.graph({ createNodes, createDependencies });
    using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
    const [first, second] = [join(fixture.path, 'first.trx'), join(fixture.path, 'second.trx')];
    writeFileSync(first, trx(PASSED, COUNTERS));
    if (report !== undefined) {
        writeFileSync(second, report);
    }
    prependPath(fixture.path, {
        dotnet: `
[ "$1" = test ] || exit 0
while [ "$1" != --results-directory ] && [ "$#" -gt 0 ]; do shift; done
[ "$#" -gt 0 ] || exit 3
first="$2/application/net10.0_arm64"
second="$2/${projectName}/net11.0_arm64"
mkdir -p "$first" "$second"
cp '${first}' "$first/test.trx"
if [ -f '${second}' ]; then
    cp '${second}' "$second/.test.TRX"
fi`,
    });

    await expect(built.execute(execute, graph, 'application', 'test--dotnet', 'release')).rejects.toThrow(error);
});

it.for([
    { syntax: 'framework option', options: ['-f', 'net11.0'] },
    { syntax: 'MSBuild property', options: ['-p:TargetFramework=net11.0'] },
])('requires a report only for the selected $syntax, including hidden filenames', async ({ options }, { built }) => {
    const graph = await built.graph({ createNodes, createDependencies });

    const words = [...options, '--', '--filter-method', '*OnlyInEleven', '--report-trx-filename', '.selected.trx'];

    await expect(built.execute(execute, graph, 'application', 'test--dotnet', 'release', { __unparsed__: words })).resolves.toStrictEqual({ success: true });
});

it('does not let a duplicate VSTest result replace another framework’s report', async ({ built }) => {
    const graph = await built.graph({ createNodes, createDependencies });
    using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
    const sample = join(fixture.path, 'sample.trx');
    writeFileSync(sample, trx(PASSED, COUNTERS));
    prependPath(fixture.path, {
        dotnet: `
[ "$1" = test ] || exit 0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --framework) framework="$2"; shift ;;
        --results-directory) out="$2"; shift ;;
    esac
    shift
done
cp '${sample}' "$out/duplicate.trx"
if [ "$framework" = net10.0 ]; then
    cp '${sample}' "$out/test.trx"
fi`,
    });
    vi.stubEnv('DOTNET_TEST_RUNNER', 'VSTest');

    await expect(built.execute(execute, graph, 'application', 'test--dotnet', 'release')).rejects.toThrow(/without its VSTest report for net11\.0/u);
});

it('keeps host tests out of the ordinary test aggregate', ({ discovered }) => {
    const targets = (name: string) => discovered.nodes[name]?.data.targets ?? {};

    expect(targets('Cases')).toHaveProperty('test--dotnet');
    expect(targets('Cases')['test--dotnet']).toMatchObject({ cache: true, options: { frameworks: ['net11.0'] } });
    expect(targets('Host')).not.toHaveProperty('test');
    expect(targets('Host')['test-host--dotnet']).toMatchObject({ cache: false });
});

it('runs only executable benchmark projects as uncached Release benchmarks', ({ discovered }) => {
    const benchmarks = Object.values(discovered.nodes).flatMap(({ name, data }) => (data.targets?.['bench--dotnet'] === undefined ? [] : [{ name, target: data.targets['bench--dotnet'] }]));

    expect(benchmarks).toMatchObject([{ name: 'Run', target: { cache: false, options: { commands: [{ command: 'dotnet build Run.csproj --configuration Release -warnAsError', forwardAllArgs: false }, 'dotnet exec bin/Release/net11.0/Run.dll'] } } }]);
});

it('selects tests after changes to project references or linked runtime inputs and hashes linked runtime inputs', async ({ workspace, discovered }) => {
    const { affectedTaskIds } = await computeAffectedTasks({
        projectGraph: discovered,
        nxJson: readNxJson(workspace.root),
        targets: ['test--dotnet', 'test-host--dotnet'],
        touchedFiles: calculateFileChanges(['libs/Core/Entry.cs']),
    });

    expect(affectedTaskIds).toStrictEqual(new Set(['Cases:test--dotnet', 'Host:test-host--dotnet']));

    const linked = await computeAffectedTasks({
        projectGraph: discovered,
        nxJson: readNxJson(workspace.root),
        targets: ['test--dotnet', 'test-host--dotnet'],
        touchedFiles: calculateFileChanges(['shared/fixture.txt']),
    });

    expect(linked.affectedTaskIds).toStrictEqual(new Set(['Cases:test--dotnet']));

    const hash = await workspace.hashed(discovered, 'Cases', 'test--dotnet');
    const edited = await workspace.write({ 'shared/fixture.txt': 'changed test input' }).graph({ createNodes, createDependencies });

    await expect(workspace.hashed(edited, 'Cases', 'test--dotnet')).resolves.not.toBe(hash);
});
