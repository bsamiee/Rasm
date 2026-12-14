import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import plugin from '@rasm/nx-dotnet';
import { decodeBdnFullJson } from '@rasm/nx-dotnet/executors/bench/decode';
import { bench } from '@rasm/nx-dotnet/executors/bench/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RHINO = {
    projectType: 'application',
    benchHost: 'rhino',
    evaluated: { configuration: 'Headless' },
    benchmarks: [
        { configuration: 'Headless', framework: 'net10.0', platform: '', arguments: [], suite: '' },
        { configuration: 'Interface', framework: 'net10.0', platform: '', arguments: ['--anyCategories', 'Interface'], suite: 'Interface' },
    ],
};

const KERNEL = 'Rasm.Core.Benchmarks.KernelBench.Run';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bdnReport = ({
    name = KERNEL,
    ns = 1000,
    alloc = 0,
    exceptions = 0,
    configuration = 'RELEASE',
    debuggerAttached = false,
    launchCount = 1,
}: {
    readonly name?: string;
    readonly ns?: number;
    readonly alloc?: number;
    readonly exceptions?: number;
    readonly configuration?: string;
    readonly debuggerAttached?: boolean;
    readonly launchCount?: number;
} = {}) =>
    Formatter.formatJson({
        HostEnvironmentInfo: { HasAttachedDebugger: debuggerAttached, Configuration: configuration, PhysicalCoreCount: 16 },
        Benchmarks: [
            {
                FullName: name,
                DisplayInfo: `${name}: Job-random`,
                Statistics: { Mean: ns },
                Measurements: [
                    { IterationMode: 'Overhead', IterationStage: 'Actual', LaunchIndex: 1, IterationIndex: 1, Operations: 100, Nanoseconds: 5 },
                    ...Array.makeBy(10, (index) => ({ IterationMode: 'Workload', IterationStage: 'Actual', LaunchIndex: (index % launchCount) + 1, IterationIndex: Math.floor(index / launchCount) + 1, Operations: 10, Nanoseconds: (ns + (index % 3)) * 10 })),
                ],
                Memory: { BytesAllocatedPerOperation: alloc, Gen0Collections: 0, Gen1Collections: 0, Gen2Collections: 0, TotalOperations: 100 },
                Metrics: [
                    { Value: alloc, Descriptor: { Id: 'Allocated Memory', Unit: 'B', TheGreaterTheBetter: false } },
                    { Value: exceptions, Descriptor: { Id: 'ExceptionFrequency', Unit: 'Count', TheGreaterTheBetter: false } },
                ],
            },
        ],
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-dotnet bench inference', () => {
    test('infers bench executor with metadata.host, ecosystem routing, and Rhino profiles without unapproved tags', async ({ workspace, report }) => {
        const graph = await workspace
            .write({
                'benchmarks/Core/Core.csproj': '<Project />',
                'benchmarks/Metal/Metal.csproj': '<Project />',
                'benchmarks/Rhino/Rhino.csproj': '<Project />',
                ...report({
                    'benchmarks/Core/Core.csproj': { projectType: 'application', benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: '', arguments: [], suite: '' }] },
                    'benchmarks/Metal/Metal.csproj': { projectType: 'application', benchHost: 'metal', benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: '', arguments: [], suite: '' }] },
                    'benchmarks/Rhino/Rhino.csproj': RHINO,
                }),
            })
            .graph(plugin, { baselinesPath: 'benchmarks/baselines', ledgerPath: 'benchmarks/ledger/decision.tsv' });

        const hostOf = (name: string): unknown => graph.nodes[name]?.data.metadata?.['host'];
        const [coreOptions, metalOptions, rhinoOptions] = await Promise.all([
            Workspace.targetOptions(bench.options, { graph, project: 'Core', target: 'bench' }),
            Workspace.targetOptions(bench.options, { graph, project: 'Metal', target: 'bench' }),
            Workspace.targetOptions(bench.options, { graph, project: 'Rhino', target: 'bench' }),
        ]);

        expect({
            core: {
                tags: graph.nodes['Core']?.data.tags,
                host: hostOf('Core'),
                executor: graph.nodes['Core']?.data.targets?.['bench']?.executor,
                options: coreOptions,
                configs: Record.keys(graph.nodes['Core']?.data.targets?.['bench']?.configurations ?? {}).toSorted(),
            },
            metal: {
                tags: graph.nodes['Metal']?.data.tags,
                host: hostOf('Metal'),
                options: metalOptions,
                configs: Record.keys(graph.nodes['Metal']?.data.targets?.['bench']?.configurations ?? {}).toSorted(),
            },
            rhino: {
                tags: graph.nodes['Rhino']?.data.tags,
                host: hostOf('Rhino'),
                options: rhinoOptions,
                configs: Record.keys(graph.nodes['Rhino']?.data.targets?.['bench']?.configurations ?? {}).toSorted(),
            },
        }).toMatchObject({
            core: {
                tags: [],
                host: undefined,
                executor: '@rasm/nx-dotnet:bench',
                options: {
                    project: 'benchmarks/Core/Core.csproj',
                    configuration: 'Release',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Core',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                },
                configs: ['analysis', 'paired', 'proxy', 'release', 'simd', 'smoke', 'trace', 'update', 'update-force'],
            },
            metal: {
                tags: [],
                host: 'metal',
                options: {
                    project: 'benchmarks/Metal/Metal.csproj',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Metal',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                    benchHost: 'metal',
                },
                configs: ['analysis', 'paired', 'proxy', 'release', 'smoke', 'trace', 'update', 'update-force'],
            },
            rhino: {
                tags: [],
                host: 'rhino',
                options: {
                    project: 'benchmarks/Rhino/Rhino.csproj',
                    configuration: 'Headless',
                    suite: 'Rhino',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Rhino',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                    benchHost: 'rhino',
                },
                configs: ['analysis', 'headless', 'interface', 'paired', 'proxy', 'smoke', 'trace', 'update', 'update-force'],
            },
        });
    });
});

describe('BDN full JSON decoder', () => {
    test('decodes Workload Actual measurements, Memory, and custom diagnoser metrics while refusing Debug or attached debugger runs', async () => {
        const suite = await Effect.runPromise(decodeBdnFullJson([{ file: 'a-report-full.json', text: bdnReport() }], { ecosystem: 'dotnet', suiteName: 'Rasm.Core.Benchmarks' }));
        const debugErr = await Effect.runPromise(decodeBdnFullJson([{ file: 'd.json', text: bdnReport({ configuration: 'Debug' }) }], { ecosystem: 'dotnet', suiteName: 'S' }).pipe(Effect.flip));
        const debuggerErr = await Effect.runPromise(decodeBdnFullJson([{ file: 'a.json', text: bdnReport({ debuggerAttached: true }) }], { ecosystem: 'dotnet', suiteName: 'S' }).pipe(Effect.flip));

        expect({
            identity: suite.benchmarks[0]?.name,
            wallCount: suite.benchmarks[0]?.metrics['wall_ns']?.samples.length,
            wallFirst: suite.benchmarks[0]?.metrics['wall_ns']?.samples[0],
            alloc: suite.benchmarks[0]?.metrics['alloc_bytes'],
            duplicateAllocation: suite.benchmarks[0]?.metrics['Allocated Memory'],
            excBudget: suite.benchmarks[0]?.metrics['exceptions']?.budget,
            debugTag: debugErr.reason._tag,
            debuggerTag: debuggerErr.reason._tag,
        }).toStrictEqual({
            identity: KERNEL,
            wallCount: 10,
            wallFirst: 1000,
            alloc: { samples: [0], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            duplicateAllocation: undefined,
            excBudget: 'zero-tolerance',
            debugTag: 'Refused',
            debuggerTag: 'Refused',
        });
    });

    test('joins iteration files and keeps companions aligned across interleaved launches', async () => {
        const series = { instructions: Array.makeBy(10, (index) => 100 + index), cycles: Array.makeBy(10, (index) => 260 + index) };
        const samples = { file: 'result-samples-CpuCounterDiagnoser.json', text: Formatter.formatJson({ [KERNEL]: { series, host: { p_core_ratio: 0.975 } } }) };
        const decoded = await Effect.runPromise(decodeBdnFullJson([{ file: 'result-report-full.json', text: bdnReport({ launchCount: 2 }), companions: [samples] }], { ecosystem: 'rhino', suiteName: 'Rhino' }));

        expect(decoded).toMatchObject({
            host: { pCoreRatio: 0.975 },
            benchmarks: [
                {
                    name: KERNEL,
                    metrics: {
                        wall_ns: {
                            rounds: [
                                [1000, 1002, 1001, 1000, 1002],
                                [1001, 1000, 1002, 1001, 1000],
                            ],
                        },
                        instructions: {
                            samples: [100, 102, 104, 106, 108, 101, 103, 105, 107, 109],
                            rounds: [
                                [100, 102, 104, 106, 108],
                                [101, 103, 105, 107, 109],
                            ],
                            budget: 'instructions',
                        },
                        cycles: {
                            rounds: [
                                [260, 262, 264, 266, 268],
                                [261, 263, 265, 267, 269],
                            ],
                            unit: 'cycles',
                        },
                    },
                },
            ],
        });
    });

    test.each([
        ['unknown case', { moved: { series: { cycles: [1] }, host: {} } }, /no corresponding benchmark/u],
        ['incomplete series', { [KERNEL]: { series: { cycles: [1] }, host: {} } }, /expected 10 actual workload samples/u],
        ['exporter error', { [KERNEL]: { series: {}, host: {}, error: 'counter samples did not align' } }, /counter samples did not align/u],
        ['colliding metric', { [KERNEL]: { series: { wall_ns: Array.replicate(42, 10) }, host: {} } }, /metric ids repeat: wall_ns/u],
    ] as const)('refuses a companion with %s', async (_, raw, detail) => {
        const companions = [{ file: 'result-samples-CpuCounterDiagnoser.json', text: Formatter.formatJson(raw) }];
        const decoded = decodeBdnFullJson([{ file: 'result-report-full.json', text: bdnReport(), companions }], { ecosystem: 'rhino', suiteName: 'Rhino' });

        await expect(Effect.runPromise(decoded)).rejects.toSatisfy(refused(detail));
    });

    test.each(['Headless', 'Interface'])('accepts the RELEASE report BenchmarkDotNet writes for an optimized %s assembly and refuses one labeled by the MSBuild configuration', async (configuration) => {
        await expect(Effect.runPromise(decodeBdnFullJson([{ file: 'report-full.json', text: bdnReport() }], { ecosystem: 'rhino', suiteName: 'Rhino' }))).resolves.toMatchObject({ ecosystem: 'rhino', suite: 'Rhino' });
        await expect(Effect.runPromise(decodeBdnFullJson([{ file: 'report-full.json', text: bdnReport({ configuration }) }], { ecosystem: 'rhino', suiteName: 'Rhino' }))).rejects.toSatisfy(refused(/optimized assembly/u));
    });
});

describe('@rasm/nx-dotnet:bench executor', () => {
    const it = test.extend('benchmarks', async ({ workspace, report }) => {
        const folder = 'benchmarks/Rhino';
        const runReport = `${folder}/report.json`;
        const series = Record.fromIterableWith(['alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods', 'live_bytes', 'footprint_bytes', 'footprint_growth_bytes', 'instructions', 'cycles'], (metric) => [metric, Array.makeBy(10, () => 1)]);
        const processOrder = join(workspace.root, 'order.txt');
        const graph = await workspace
            .write({
                [`${folder}/Rhino.csproj`]: '<Project />',
                [runReport]: bdnReport({ alloc: 128 }),
                [`${folder}/samples.json`]: Formatter.formatJson({ [KERNEL]: { series, host: {} } }),
                ...report({ [`${folder}/Rhino.csproj`]: RHINO }),
            })
            .graph(plugin, { baselinesPath: 'baselines', ledgerPath: 'benchmarks/ledger/decision.tsv' });
        Workspace.prependPath(join(workspace.root, '.bin'), {
            dotnet: [
                'if [ "$1" = "build" ]; then exit 0; fi',
                '[ "$1" = "run" ] || exit 18',
                'case " $* " in *" --project "*" --framework net10.0 -- --artifacts "*) ;; *) exit 19 ;; esac',
                'case "$BENCH_PROFILE" in default|smoke|proxy) ;; *) exit 20 ;; esac',
                'case " $* " in *" --job "*) exit 21 ;; esac',
                'while [ $# -gt 0 ]; do case "$1" in --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done',
                'mkdir -p "$artifacts/results"',
                'cp report.json "$artifacts/results/Rhino-report-full.json"',
                'cp samples.json "$artifacts/results/Rhino-samples-runtime.json"',
                'cp samples.json "$artifacts/results/Rhino.runtime.json"',
                'printf trace > "$artifacts/results/Rhino.nettrace"',
                'case "$PWD" in "$FIXTURE_HEAD") echo head ;; *) echo base ;; esac >> "$FIXTURE_ORDER"',
            ].join('\n'),
        });
        vi.stubEnv('FIXTURE_HEAD', join(workspace.root, folder));
        vi.stubEnv('FIXTURE_ORDER', processOrder);
        const baseline = Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'rhino', suite: 'Rhino', cpuCores: 16, platform, arch });
        return { runReport, processOrder, task: { graph, project: 'Rhino', target: 'bench' }, baseline, ledger: join(workspace.root, 'benchmarks/ledger/decision.tsv') };
    });

    it('stores counts through update, rejects regressions and ignores timing changes in stored mode', async ({ workspace, benchmarks: { task, baseline, ledger, runReport } }) => {
        const repository = workspace.committed();
        const smoke = await workspace.execute(bench, { ...task, configuration: 'smoke' });
        const proxy = await workspace.execute(bench, { ...task, configuration: 'proxy' });
        const writtenByDiagnostics = existsSync(baseline);
        const missing = await workspace.execute(bench, task).catch((error: unknown) => error);
        const updated = await workspace.execute(bench, { ...task, configuration: 'update' });
        repository('add', '--', baseline);
        repository('commit', '--quiet', '--message', 'count baseline');
        const saved = readFileSync(baseline, 'utf-8');

        workspace.write({ [runReport]: bdnReport({ ns: 1400, alloc: 128 }) });
        const timingChange = await workspace.execute(bench, task);

        workspace.write({ [runReport]: bdnReport({ alloc: 256 }) });
        const allocation = await workspace.execute(bench, task).catch((error: unknown) => error);
        const loosened = await workspace.execute(bench, { ...task, configuration: 'update' }).catch((error: unknown) => error);

        workspace.write({ [runReport]: bdnReport({ alloc: 128, exceptions: 1 }) });
        const exception = await workspace.execute(bench, task).catch((error: unknown) => error);

        expect({
            smoke: smoke.success,
            proxy: proxy.success,
            writtenByDiagnostics,
            missing: refused(/committed count baseline/u)(missing),
            updated: updated.success,
            timingChange: timingChange.success,
            allocation: refused(/alloc_bytes/u)(allocation),
            loosened: refused(/floor-guard rejected loosened benchmark baseline/u)(loosened),
            exception: refused(/zero-tolerance/u)(exception),
        }).toStrictEqual({ smoke: true, proxy: true, writtenByDiagnostics: false, missing: true, updated: true, timingChange: true, allocation: true, loosened: true, exception: true });
        expect(readFileSync(baseline, 'utf-8')).toBe(saved);
        expect(readFileSync(ledger, 'utf-8')).toContain('median-regression');
    });

    it('collects paired times in alternating base and head processes and leaves count baselines alone', async ({ workspace, benchmarks: { task, baseline, processOrder, ledger, runReport } }) => {
        workspace.committed();
        workspace.write({ [runReport]: bdnReport({ ns: 1400, alloc: 128 }) });
        const rejected = await workspace.execute(bench, { ...task, configuration: 'paired' }, { baseRef: 'main' }).catch((error: unknown) => error);
        const order = readFileSync(processOrder, 'utf-8').trim().split('\n');

        expect(order.length).toBeGreaterThan(2);
        expect({
            regression: refused(/wall_ns/u)(rejected),
            order,
            wroteBaseline: existsSync(baseline),
            recorded: readFileSync(ledger, 'utf-8').includes('paired'),
        }).toStrictEqual({ regression: true, order: Array.makeBy(order.length / 2, (index) => (index % 2 === 0 ? ['base', 'head'] : ['head', 'base'])).flat(), wroteBaseline: false, recorded: true });
    });
});
