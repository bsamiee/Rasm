import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import plugin from '@rasm/nx-dotnet';
import { bench } from '@rasm/nx-dotnet/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Array, Formatter, Record } from 'effect';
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

const bdnReport = ({ ns = 1000, alloc = 0, exceptions = 0 }: { readonly ns?: number; readonly alloc?: number; readonly exceptions?: number } = {}) =>
    Formatter.formatJson({
        HostEnvironmentInfo: { HasAttachedDebugger: false, Configuration: 'RELEASE', PhysicalCoreCount: 16 },
        Benchmarks: [
            {
                FullName: KERNEL,
                DisplayInfo: `${KERNEL}: Job-random`,
                Statistics: { Mean: ns },
                Measurements: [
                    { IterationMode: 'Overhead', IterationStage: 'Actual', LaunchIndex: 1, IterationIndex: 1, Operations: 100, Nanoseconds: 5 },
                    ...Array.makeBy(10, (index) => ({ IterationMode: 'Workload', IterationStage: 'Actual', LaunchIndex: 1, IterationIndex: index + 1, Operations: 10, Nanoseconds: (ns + (index % 3)) * 10 })),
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

describe('@rasm/nx-dotnet:bench executor', () => {
    const it = test.extend('benchmarks', async ({ workspace, report }) => {
        const folder = 'benchmarks/Rhino';
        const runReport = `${folder}/report.json`;
        const series = Record.fromIterableWith(['alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods', 'live_bytes', 'footprint_bytes', 'footprint_growth_bytes', 'instructions', 'cycles'], (metric) => [metric, Array.makeBy(10, () => 1)]);
        const processOrder = join(workspace.root, 'order.txt');
        const graph = await workspace.write({ [`${folder}/Rhino.csproj`]: '<Project />', [runReport]: bdnReport({ alloc: 128 }), [`${folder}/samples.json`]: Formatter.formatJson({ [KERNEL]: { series, host: {} } }), ...report({ [`${folder}/Rhino.csproj`]: RHINO }) }).graph(plugin);
        workspace.commands({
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
        const baseline = Suite.resolvePath({ directory: join(workspace.root, 'benchmarks/baselines'), ecosystem: 'rhino', suite: 'Rhino', cpuCores: 16, platform, arch });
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
            missing: matchError(/committed count baseline/v)(missing),
            updated: updated.success,
            timingChange: timingChange.success,
            allocation: matchError(/alloc_bytes/v)(allocation),
            loosened: matchError(/floor-guard rejected loosened benchmark baseline/v)(loosened),
            exception: matchError(/zero-tolerance/v)(exception),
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
        expect({ regression: matchError(/wall_ns/v)(rejected), order, wroteBaseline: existsSync(baseline), recorded: readFileSync(ledger, 'utf-8').includes('paired') }).toStrictEqual({
            regression: true,
            order: Array.makeBy(order.length / 2, (index) => (index % 2 === 0 ? ['base', 'head'] : ['head', 'base'])).flat(),
            wroteBaseline: false,
            recorded: true,
        });
    });
});
