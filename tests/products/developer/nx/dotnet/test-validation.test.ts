import { existsSync, mkdtempDisposableSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { test as testDotnet } from '@rasm/nx-dotnet/executors/test/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = 'tests/application/application.csproj';
const ASSETS = 'tests/application/obj/project.assets.json';
const TEST_ID = 'be2d8677-bba3-4c7f-89c4-b1b509202f4f';
const EXECUTION_ID = '15b76cf3-910e-434b-80bc-f63011397fa8';
const IDS = `testId="${TEST_ID}" executionId="${EXECUTION_ID}"`;
const PASSED = `<UnitTestResult ${IDS} outcome="Passed" />`;
const COUNTERS = 'total="1" executed="1" passed="1" failed="0" error="0" timeout="0" aborted="0" inconclusive="0" passedButRunAborted="0" notRunnable="0" notExecuted="0" disconnected="0" warning="0" completed="0" inProgress="0" pending="0"';
const BENCHMARK = '<PackageReference Include="BenchmarkDotNet" />';
const CORE_REFERENCE = '<ProjectReference Include="../../libs/Core/Core.csproj" />';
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
                        options: {
                            project: PROJECT,
                            configuration: 'Debug',
                            frameworks: ['net11.0', 'net10.0'],
                            resultsDirectory: 'tests/application/TestResults/application.csproj',
                            assetsFile: ASSETS,
                        },
                        configurations: {
                            release: { configuration: 'Release' },
                        },
                    },
                },
            },
        },
    },
    dependencies: {},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (properties: string, items: string) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net11.0</TargetFramework>${properties}</PropertyGroup><ItemGroup>${items}</ItemGroup></Project>`;

const DISCOVERY_FILES = {
    'tests/host/Host.csproj': project('<IsTestProject>true</IsTestProject><TestHost>metal</TestHost>', CORE_REFERENCE),
    'tests/cases/Cases.csproj': project('<IsTestProject>true</IsTestProject>', `${CORE_REFERENCE}<Content Include="../../shared/fixture.txt" Link="fixture.txt" />`),
    'shared/fixture.txt': 'external test input',
    'libs/Core/Core.csproj': project('', ''),
    'libs/Core/Entry.cs': 'internal sealed class Entry;',
    'bench/run/Run.csproj': project('<OutputType>Exe</OutputType>', BENCHMARK),
    'bench/library/Library.csproj': project('', BENCHMARK),
    'apps/tool/Tool.csproj': project('<OutputType>Exe</OutputType>', ''),
};

const trx = ({ results = PASSED, counters = COUNTERS, outcome = 'Completed', info = '' }: Partial<Record.ReadonlyRecord<'results' | 'counters' | 'outcome' | 'info', string>> = {}) =>
    `<TestRun xmlns="http://microsoft.com/schemas/VisualStudio/TeamTest/2010" id="714ca03d-b2d2-4572-a9e1-45ca2dec0726"><Results>${results}</Results><TestDefinitions><UnitTest id="${TEST_ID}"><Execution id="${EXECUTION_ID}" /></UnitTest></TestDefinitions><TestEntries><TestEntry ${IDS} /></TestEntries><ResultSummary outcome="${outcome}"><Counters ${counters} />${info}</ResultSummary></TestRun>`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('trxWorkspace', ({ workspace }) =>
        workspace.write({
            'global.json': Formatter.formatJson({ test: { runner: 'Microsoft.Testing.Platform' } }),
            [PROJECT]: '<Project Sdk="Microsoft.NET.Sdk" />',
            [ASSETS]: '{}',
        }))
    .extend('discovered', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(DISCOVERY_FILES).graph(plugin) }));

describe('TRX report validation and restore skipping', () => {
    it('skips redundant dotnet restore when assetsFile exists and restores only when absent', async ({ trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-skip-restore-'));
        const log = join(fixture.path, 'verbs.log');
        const sample = join(fixture.path, 'sample.trx');
        writeFileSync(sample, trx());
        Workspace.prependPath(fixture.path, {
            dotnet: `echo "$1" >> '${log}'
[ "$1" = restore ] && exit 0
[ "$1" = test ] || exit 0
while [ "$1" != --results-directory ] && [ "$#" -gt 0 ]; do shift; done
mkdir -p "$2/application/net10.0_arm64" "$2/application/net11.0_arm64"
cp '${sample}' "$2/application/net10.0_arm64/test.trx"
cp '${sample}' "$2/application/net11.0_arm64/test.trx"`,
        });

        await expect(trxWorkspace.execute(testDotnet, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['test']);

        await expect(trxWorkspace.execute(testDotnet, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' }, { assetsFile: 'tests/application/obj/missing.assets.json' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['test', 'restore', 'test']);
        expect(existsSync(join(trxWorkspace.root, 'tests/application/obj/missing.assets.json'))).toBe(false);
    });

    it.for([
        { case: 'plain text', report: 'runner did not produce XML', error: /XML/u },
        { case: 'empty report', report: '', error: /nonempty TRX/u },
        { case: 'mismatched XML', report: trx().replace('</Results>', '</Other>'), error: /XML/u },
        { case: 'invalid XML character reference', report: trx({ results: PASSED.replace('outcome=', 'testName="&#0;" outcome=') }), error: /XML/u },
        { case: 'document type declaration', report: `<!DOCTYPE TestRun>${trx()}`, error: /document type/u },
        { case: 'no tests', report: trx({ results: '', counters: COUNTERS.replaceAll('="1"', '="0"') }), error: /no tests/u },
        { case: 'incomplete report', report: trx({ results: '' }), error: /1 passed.*0 results/u },
        { case: 'unlisted execution', report: trx().replace(`<TestEntry ${IDS} />`, ''), error: /definitions and entries/u },
        { case: 'duplicate executions', report: trx({ results: PASSED.repeat(2), counters: COUNTERS.replaceAll('="1"', '="2"') }), error: /definitions and entries/u },
        { case: 'skipped test', report: trx({ results: PASSED.replace('Passed', 'NotExecuted') }), error: /NotExecuted/u },
        { case: 'warning', report: trx({ info: '<RunInfos><RunInfo outcome="Warning"><Text>adapter warning</Text></RunInfo></RunInfos>' }), error: /adapter warning/u },
        { case: 'missing warning counter', report: trx({ counters: COUNTERS.replace('warning="0"', '') }), error: /warning=missing/u },
        { case: 'aborted run', report: trx({ outcome: 'Aborted' }), error: /Aborted/u },
        { case: 'one missing framework report', report: undefined, error: /net11\.0/u },
        { case: 'report in another project’s folder', report: trx(), projectName: 'different-project', error: /net11\.0/u },
    ])('rejects $case after a successful process and a valid sibling report', async ({ report, projectName = 'application', error }, { trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
        const first = join(fixture.path, 'first.trx');
        const second = join(fixture.path, 'second.trx');
        writeFileSync(first, trx());
        if (report !== undefined) {
            writeFileSync(second, report);
        }
        Workspace.prependPath(fixture.path, {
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

        await expect(trxWorkspace.execute(testDotnet, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).rejects.toThrow(error);
    });

    it('does not let a duplicate VSTest result replace another framework’s report', async ({ trxWorkspace }) => {
        using fixture = mkdtempDisposableSync(join(tmpdir(), 'dotnet-reports-'));
        const sample = join(fixture.path, 'sample.trx');
        writeFileSync(sample, trx());
        Workspace.prependPath(fixture.path, {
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

        await expect(trxWorkspace.execute(testDotnet, { graph: STUB_GRAPH, project: 'application', target: 'test', configuration: 'release' })).rejects.toThrow(/without its VSTest report for net11\.0/u);
    });
});

describe('test host, benchmark, and affected discovery', () => {
    it('keeps host tests out of the ordinary test target and records metadata.host with zero tags', ({ discovered: { graph } }) => {
        const targets = (name: string) => graph.nodes[name]?.data.targets ?? {};
        const hostMetadata: unknown = graph.nodes['Host']?.data.metadata?.['host'];

        expect({
            casesTest: targets('Cases')['test'],
            hostHasTest: 'test' in targets('Host'),
            hostTest: targets('Host')['test-host'],
            hostMetadata,
            hostTags: graph.nodes['Host']?.data.tags ?? [],
        }).toMatchObject({
            casesTest: { cache: true, options: { frameworks: ['net11.0'] } },
            hostHasTest: false,
            hostTest: { cache: false },
            hostMetadata: 'metal',
            hostTags: [],
        });
    });

    it('packs each NxTestPackage project, and no referenced project, before running host tests', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tests/installed/Installed.csproj': project('<IsTestProject>true</IsTestProject><TestHost>rhino</TestHost>', `${CORE_REFERENCE}<NxTestPackage Include="Plugin" />`),
                'libs/Core/Core.csproj': project('<IsPackable>true</IsPackable>', ''),
                'apps/Plugin/Plugin.csproj': project('<IsPackable>true</IsPackable>', ''),
            })
            .graph(plugin);
        const { tasks, dependencies } = createTaskGraph(graph, {}, ['Installed'], ['test-host'], undefined, {});

        expect({ edges: new Set(graph.dependencies['Installed']), tasks: new Set(Record.keys(tasks)), hostTest: new Set(dependencies['Installed:test-host']?.map(({ id }) => id)) }).toStrictEqual({
            edges: new Set([
                { source: 'Installed', target: 'Core', type: 'static' },
                { source: 'Installed', target: 'Plugin', type: 'implicit' },
            ]),
            tasks: new Set(['Installed:test-host', 'Installed:build', 'Core:build', 'Plugin:pack', 'Plugin:build']),
            hostTest: new Set(['Installed:build', 'Plugin:pack']),
        });
    });

    it('runs only executable benchmark projects as uncached Release benchmarks', ({ discovered: { graph } }) => {
        const benchmarks = Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['bench'] === undefined ? [] : [{ name, target: data.targets['bench'] }]));

        expect(benchmarks).toMatchObject([
            {
                name: 'Run',
                target: {
                    executor: '@rasm/nx-dotnet:bench',
                    cache: false,
                    parallelism: false,
                    options: { project: 'bench/run/Run.csproj', frameworks: ['net11.0'], ecosystem: 'dotnet', baselinesDir: 'tests/benchmarks/baselines', ledgerPath: 'tests/benchmarks/ledger/decision.tsv' },
                    configurations: { update: { updateBaseline: true }, smoke: { profile: 'smoke' } },
                },
            },
        ]);
    });

    it('selects tests after changes to project references or linked runtime inputs and hashes linked runtime inputs', async ({ workspace }) => {
        const discovered = await workspace.write(DISCOVERY_FILES).graph(plugin);
        const { affectedTaskIds } = await computeAffectedTasks({
            projectGraph: discovered,
            nxJson: readNxJson(workspace.root),
            targets: ['test', 'test-host'],
            touchedFiles: calculateFileChanges(['libs/Core/Entry.cs']),
        });

        expect(affectedTaskIds).toStrictEqual(new Set(['Cases:test', 'Host:test-host']));

        const linked = await computeAffectedTasks({
            projectGraph: discovered,
            nxJson: readNxJson(workspace.root),
            targets: ['test', 'test-host'],
            touchedFiles: calculateFileChanges(['shared/fixture.txt']),
        });

        expect(linked.affectedTaskIds).toStrictEqual(new Set(['Cases:test']));

        const hash = await workspace.hashed({ graph: discovered, project: 'Cases', target: 'test' });
        const edited = await workspace.write({ 'shared/fixture.txt': 'changed test input' }).graph(plugin);

        await expect(workspace.hashed({ graph: edited, project: 'Cases', target: 'test' })).resolves.not.toBe(hash);
    });
});
