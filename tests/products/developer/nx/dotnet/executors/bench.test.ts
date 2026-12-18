import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { bench } from '@rasm/nx-dotnet/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Array, Formatter, Predicate, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/msbuild-analyzer';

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
                    { Value: 1, Descriptor: { Id: 'alloc_count', Unit: 'Count', TheGreaterTheBetter: false } },
                    ...['live_bytes', 'footprint_bytes', 'footprint_growth_bytes'].map((Id) => ({ Value: 4_096, Descriptor: { Id, Unit: 'B', TheGreaterTheBetter: false } })),
                ],
            },
        ],
    });
const lines = (file: string) => readFileSync(file, 'utf-8').trim().split('\n').filter(Boolean);
const published = (file: string): unknown => JSON.parse(readFileSync(file, 'utf-8'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-dotnet:bench executor', () => {
    const it = test.extend('benchmarks', async ({ workspace, report }) => {
        const folder = 'benchmarks/Rhino';
        const runReport = `${folder}/report.json`;
        const series = Record.fromIterableWith(['gc_pause_ns', 'jit_ns', 'jit_methods', 'instructions', 'cycles'], (metric) => [metric, Array.replicate(1, 10)]);
        const processOrder = join(workspace.root, 'order.txt');
        const prepared = join(workspace.root, 'prepared.txt');
        const graph = await workspace.write({ [`${folder}/Rhino.csproj`]: '<Project />', [runReport]: bdnReport({ alloc: 128 }), [`${folder}/samples.json`]: Formatter.formatJson({ [KERNEL]: { series, host: {} } }), 'order.txt': '', 'prepared.txt': '', ...report({ [`${folder}/Rhino.csproj`]: RHINO }) }).graph(plugin);
        const recorded = (name: string) => [`case "$1" in store) echo "$FIXTURE_STORE"; exit 0 ;; esac`, `printf '%s|${name} %s\\n' "$PWD" "$*" >> "$FIXTURE_PREPARED"`].join('\n');
        workspace.commands({
            caffeinate: '[ "$1" = "-dims" ] || exit 17\nshift\nexec "$@"',
            dotnet: [
                '[ "$1" = "run" ] && [ "$2" = "--no-build" ] || exit 18',
                'case " $* " in *" --project "*" --framework net10.0 -- --artifacts "*" --exporters fulljson "*) ;; *) exit 19 ;; esac',
                'case "$BENCH_PROFILE" in default|smoke|proxy) ;; *) exit 20 ;; esac',
                'while [ $# -gt 0 ]; do case "$1" in --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done',
                'mkdir -p "$artifacts/results"',
                'cp report.json "$artifacts/results/Rhino-report-full.json"',
                'cp samples.json "$artifacts/results/Rhino-samples-runtime.json"',
                'cp samples.json "$artifacts/results/Rhino.runtime.json"',
                '[ -f missing-trace ] || printf trace > "$artifacts/results/Rhino.nettrace"',
                'case "$PWD" in "$FIXTURE_HEAD") echo head ;; *) echo base ;; esac >> "$FIXTURE_ORDER"',
            ].join('\n'),
            ...Record.fromIterableWith(['npm', 'npx', 'pnpm'], (name) => [name, recorded(name)] as const),
        });
        vi.stubEnv('FIXTURE_HEAD', join(workspace.root, folder));
        vi.stubEnv('FIXTURE_ORDER', processOrder);
        vi.stubEnv('FIXTURE_PREPARED', prepared);
        vi.stubEnv('FIXTURE_STORE', join(workspace.root, 'store'));
        const task = { graph, project: 'Rhino', target: 'bench' };
        const { outputDir } = await workspace.targetOptions(bench.options, task);
        return { folder, runReport, processOrder, prepared, task, suiteReport: join(workspace.root, outputDir, 'suite.json') };
    });

    it('runs smoke and proxy once in the workspace with no merge-base checkout, publishing a head-only report', async ({ workspace, benchmarks: { task, processOrder, prepared, suiteReport } }) => {
        workspace.committed();
        const smoke = await workspace.execute(bench, { ...task, configuration: 'smoke' });
        const proxy = await workspace.execute(bench, { ...task, configuration: 'proxy' });

        expect({ smoke: smoke.success, proxy: proxy.success, order: lines(processOrder), prepared: lines(prepared), base: Predicate.hasProperty(published(suiteReport), 'base') }).toStrictEqual({ smoke: true, proxy: true, order: ['head', 'head'], prepared: [], base: false });
    });

    it('interleaves merge-base and workspace processes, restores the base through the bench task graph, and refuses a wall_ns regression', async ({ workspace, benchmarks: { task, processOrder, prepared, runReport, suiteReport } }) => {
        workspace.committed();
        workspace.write({ [runReport]: bdnReport({ ns: 1400, alloc: 128 }) });
        const rejected = await workspace.execute(bench, task).catch((error: unknown) => error);
        const order = lines(processOrder);
        const steps = lines(prepared).map((line) => line.split('|'));

        expect(order.length).toBeGreaterThan(2);
        expect({
            regression: matchError(/wall_ns/v)(rejected),
            order,
            outsideWorkspace: steps.every(([at]) => at !== workspace.root),
            built: steps.some(([, command]) => /nx run Rhino:build\b/v.test(command ?? '')),
            compared: Predicate.hasProperty(published(suiteReport), 'comparisons'),
        }).toStrictEqual({ regression: true, order: Array.makeBy(order.length / 2, (index) => (index % 2 === 0 ? ['base', 'head'] : ['head', 'base'])).flat(), outsideWorkspace: true, built: true, compared: true });
    });

    it('refuses a candidate that recorded timings without its runtime trace', async ({ workspace, benchmarks: { folder, task } }) => {
        workspace.committed();
        workspace.write({ [`${folder}/missing-trace`]: '' });

        await expect(workspace.execute(bench, task)).rejects.toSatisfy(matchError(/Expected 1 nonempty \*\.nettrace files, found 0/v));
    });
});
