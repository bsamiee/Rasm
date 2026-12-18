import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempDisposableSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { normalizePath, type ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { runTests } from '@rasm/nx-dotnet/executors/test/executor';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../../..');
const APPLICATION = 'Application.Tests';
const PROJECT_FILE = `${APPLICATION}.csproj`;
const PROJECT = `tests/application/${PROJECT_FILE}`;
const STUB_PROJECT = 'tests/application/application.csproj';
const ASSETS = 'tests/application/obj/project.assets.json';
const RELEASE_TEST = { project: APPLICATION, target: 'test', configuration: 'release' } as const;
const RESULTS = `tests/application/TestResults/${PROJECT_FILE}`;
const TEST_ID = 'be2d8677-bba3-4c7f-89c4-b1b509202f4f';
const EXECUTION_ID = '15b76cf3-910e-434b-80bc-f63011397fa8';
const IDS = `testId="${TEST_ID}" executionId="${EXECUTION_ID}"`;
const PASSED = `<UnitTestResult ${IDS} outcome="Passed" />`;
const COUNTERS = 'total="1" executed="1" passed="1" failed="0" error="0" timeout="0" aborted="0" inconclusive="0" passedButRunAborted="0" notRunnable="0" notExecuted="0" disconnected="0" warning="0" completed="0" inProgress="0" pending="0"';
const STUB_GRAPH: ProjectGraph = {
    nodes: {
        application: {
            name: 'application',
            type: 'lib',
            data: {
                root: 'tests/application',
                targets: { test: { executor: '@rasm/nx-dotnet:test', options: { project: STUB_PROJECT, configuration: 'Debug', frameworks: ['net11.0', 'net10.0'], resultsDirectory: 'tests/application/TestResults/application.csproj', assetsFile: ASSETS }, configurations: { release: { configuration: 'Release' } } } },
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const trx = ({ results = PASSED, counters = COUNTERS, outcome = 'Completed', info = '' }: Partial<Record.ReadonlyRecord<'results' | 'counters' | 'outcome' | 'info', string>> = {}) =>
    `<TestRun xmlns="http://microsoft.com/schemas/VisualStudio/TeamTest/2010" id="714ca03d-b2d2-4572-a9e1-45ca2dec0726"><Results>${results}</Results><TestDefinitions><UnitTest id="${TEST_ID}"><Execution id="${EXECUTION_ID}" /></UnitTest></TestDefinitions><TestEntries><TestEntry ${IDS} /></TestEntries><ResultSummary outcome="${outcome}"><Counters ${counters} />${info}</ResultSummary></TestRun>`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('built', { scope: 'file' }, async ({ fileWorkspace }) => {
        execFileSync(...fileWorkspace.write(FIXTURE).spawned('dotnet', ['build', PROJECT, '-c', 'Release'], { stdio: 'inherit' }));
        const graph = await fileWorkspace.graph(plugin);
        return { workspace: fileWorkspace, graph };
    })
    .extend('trxWorkspace', ({ workspace }) => workspace.write({ 'global.json': Formatter.formatJson({ test: { runner: 'Microsoft.Testing.Platform' } }), [STUB_PROJECT]: '<Project Sdk="Microsoft.NET.Sdk" />', [ASSETS]: '{}' }));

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
    workspace.write(Record.fromIterableWith(reports(), (file) => [file, null]));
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

describe('TRX report validation and restore skipping', () => {
    it('skips redundant dotnet restore when assetsFile exists and restores only when absent', async ({ trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-skip-restore-'));
        const log = join(fixture.path, 'verbs.log');
        const sample = join(fixture.path, 'sample.trx');
        writeFileSync(sample, trx());
        trxWorkspace.commands(
            {
                dotnet: `echo "$1" >> '${log}'
[ "$1" = restore ] && exit 0
[ "$1" = test ] || exit 0
while [ "$1" != --results-directory ] && [ "$#" -gt 0 ]; do shift; done
mkdir -p "$2/application/net10.0_arm64" "$2/application/net11.0_arm64"
cp '${sample}' "$2/application/net10.0_arm64/test.trx"
cp '${sample}' "$2/application/net11.0_arm64/test.trx"`,
            },
            { folder: fixture.path },
        );

        await expect(trxWorkspace.execute(runTests, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['test']);

        await expect(trxWorkspace.execute(runTests, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' }, { assetsFile: 'tests/application/obj/missing.assets.json' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['test', 'restore', 'test']);
        expect(existsSync(join(trxWorkspace.root, 'tests/application/obj/missing.assets.json'))).toBe(false);
    });

    it.for([
        { case: 'plain text', report: 'runner did not produce XML', error: /XML/v },
        { case: 'empty report', report: '', error: /nonempty TRX/v },
        { case: 'document type declaration', report: `<!DOCTYPE TestRun>${trx()}`, error: /document type/v },
        { case: 'no tests', report: trx({ results: '', counters: COUNTERS.replaceAll('="1"', '="0"') }), error: /no tests/v },
        { case: 'skipped test', report: trx({ results: PASSED.replace('Passed', 'NotExecuted') }), error: /NotExecuted/v },
        { case: 'warning', report: trx({ info: '<RunInfos><RunInfo outcome="Warning"><Text>adapter warning</Text></RunInfo></RunInfos>' }), error: /adapter warning/v },
        { case: 'aborted run', report: trx({ outcome: 'Aborted' }), error: /Aborted/v },
        { case: 'one missing framework report', report: undefined, error: /net11\.0/v },
        { case: 'report in another project’s folder', report: trx(), projectName: 'different-project', error: /net11\.0/v },
    ])('rejects $case after a successful process and a valid sibling report', async ({ report, projectName = 'application', error }, { trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
        const first = join(fixture.path, 'first.trx');
        const second = join(fixture.path, 'second.trx');
        writeFileSync(first, trx());
        [report].filter((written) => written !== undefined).forEach((written) => writeFileSync(second, written));
        trxWorkspace.commands(
            {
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
            },
            { folder: fixture.path },
        );

        await expect(trxWorkspace.execute(runTests, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).rejects.toThrow(error);
    });

    it('does not let a duplicate VSTest result replace another framework’s report', async ({ trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
        const sample = join(fixture.path, 'sample.trx');
        writeFileSync(sample, trx());
        trxWorkspace.commands(
            {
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
            },
            { folder: fixture.path },
        );
        vi.stubEnv('DOTNET_TEST_RUNNER', 'VSTest');

        await expect(trxWorkspace.execute(runTests, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).rejects.toThrow(/without its VSTest report for net11\.0/v);
    });
});
