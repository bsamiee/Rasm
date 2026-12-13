import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import plugin from '@rasm/nx-dotnet';
import { decodeBdnFullJson } from '@rasm/nx-dotnet/executors/bench/decode';
import { bench } from '@rasm/nx-dotnet/executors/bench/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const bdnReport = ({
    name = 'Rasm.Core.Benchmarks.KernelBench.Run',
    ns = 1000,
    alloc = 0,
    gpuMs = 0.5,
    exceptions = 0,
    configuration = 'RELEASE',
    debuggerAttached = false,
}: {
    readonly name?: string;
    readonly ns?: number;
    readonly alloc?: number;
    readonly gpuMs?: number;
    readonly exceptions?: number;
    readonly configuration?: string;
    readonly debuggerAttached?: boolean;
} = {}) =>
    Formatter.formatJson({
        HostEnvironmentInfo: { HasAttachedDebugger: debuggerAttached, Configuration: configuration },
        Benchmarks: [
            {
                FullName: name,
                DisplayInfo: `${name}: Job-random`,
                Statistics: { Mean: ns },
                Measurements: [{ IterationMode: 'Overhead', IterationStage: 'Actual', Operations: 100, Nanoseconds: 5 }, ...Array.makeBy(10, (index) => ({ IterationMode: 'Workload', IterationStage: 'Actual', Operations: 10, Nanoseconds: (ns + (index % 3)) * 10 }))],
                Memory: { BytesAllocatedPerOperation: alloc, Gen0Collections: 0, Gen1Collections: 0, Gen2Collections: 0, TotalOperations: 100 },
                Metrics: [
                    { Value: gpuMs, Descriptor: { Id: 'MetalGpuMs', Unit: 'ms', TheGreaterTheBetter: false } },
                    { Value: exceptions, Descriptor: { Id: 'ExceptionFrequency', Unit: 'Count', TheGreaterTheBetter: false } },
                ],
            },
        ],
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-dotnet bench inference', () => {
    test('infers bench executor with bench:headless vs bench:host tags, metadata.host, ecosystem routing, and Rhino profiles', async ({ workspace, report }) => {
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
            .graph(plugin);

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
            },
            rhino: {
                tags: graph.nodes['Rhino']?.data.tags,
                host: hostOf('Rhino'),
                options: rhinoOptions,
                configs: Record.keys(graph.nodes['Rhino']?.data.targets?.['bench']?.configurations ?? {}).toSorted(),
            },
        }).toMatchObject({
            core: {
                tags: ['bench:headless'],
                host: undefined,
                executor: '@rasm/nx-dotnet:bench',
                options: {
                    project: 'benchmarks/Core/Core.csproj',
                    configuration: 'Release',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Core',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                    ecosystem: 'dotnet',
                },
                configs: ['analysis', 'proxy', 'release', 'simd', 'smoke', 'update'],
            },
            metal: {
                tags: ['bench:host'],
                host: 'metal',
                options: {
                    project: 'benchmarks/Metal/Metal.csproj',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Metal',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                    ecosystem: 'dotnet',
                    benchHost: 'metal',
                },
            },
            rhino: {
                tags: ['bench:host'],
                host: 'rhino',
                options: {
                    project: 'benchmarks/Rhino/Rhino.csproj',
                    configuration: 'Headless',
                    suite: 'Rhino',
                    frameworks: ['net10.0'],
                    outputDir: '.artifacts/dotnet/bench/Rhino',
                    baselinesDir: 'benchmarks/baselines',
                    ledgerPath: 'benchmarks/ledger/decision.tsv',
                    ecosystem: 'rhino',
                    benchHost: 'rhino',
                },
                configs: ['headless', 'interface', 'proxy', 'smoke', 'update'],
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
            allocBudget: suite.benchmarks[0]?.metrics['allocated_bytes']?.budget,
            gpuUnit: suite.benchmarks[0]?.metrics['MetalGpuMs']?.unit,
            excBudget: suite.benchmarks[0]?.metrics['ExceptionFrequency']?.budget,
            debugTag: debugErr.reason._tag,
            debuggerTag: debuggerErr.reason._tag,
        }).toStrictEqual({
            identity: 'Rasm.Core.Benchmarks.KernelBench.Run',
            wallCount: 10,
            wallFirst: 1000,
            allocBudget: 'zero-tolerance',
            gpuUnit: 'ms',
            excBudget: 'zero-tolerance',
            debugTag: 'Refused',
            debuggerTag: 'Refused',
        });
    });

    test.each(['Headless', 'Interface'])('accepts the RELEASE report BenchmarkDotNet writes for an optimized %s assembly and refuses one labeled by the MSBuild configuration', async (configuration) => {
        await expect(Effect.runPromise(decodeBdnFullJson([{ file: 'report-full.json', text: bdnReport() }], { ecosystem: 'rhino', suiteName: 'Rhino' }))).resolves.toMatchObject({ ecosystem: 'rhino', suite: 'Rhino' });
        await expect(Effect.runPromise(decodeBdnFullJson([{ file: 'report-full.json', text: bdnReport({ configuration }) }], { ecosystem: 'rhino', suiteName: 'Rhino' }))).rejects.toSatisfy(refused(/optimized assembly/u));
    });
});

describe('@rasm/nx-dotnet:bench executor', () => {
    test('records the first gated run as baseline under ecosystem/platform-arch, updates it, enforces latency, zero-alloc, exception, and git ratchet gates, and skips baseline gating in smoke and proxy profiles', async ({ workspace, report }) => {
        const graph = await workspace
            .write({
                'benchmarks/Rhino/Rhino.csproj': '<Project />',
                'benchmarks/Rhino/bin/Release/Rhino.dll': '',
                ...report({
                    'benchmarks/Rhino/Rhino.csproj': RHINO,
                }),
            })
            .graph(plugin, { benchOutputPath: '.artifacts/dotnet/bench/{projectName}', baselinesPath: 'baselines' });

        const stubDotnet = [
            'if [ "$1" = "build" ]; then exit 0; fi',
            '[ "$1" = "run" ] || exit 18',
            'case " $* " in *" --project "*" --framework net10.0 -- --artifacts "*) ;; *) exit 19 ;; esac',
            'case "$BENCH_PROFILE" in smoke) case " $* " in *" --job dry "*) ;; *) exit 20 ;; esac ;; proxy) case " $* " in *" --job short "*) ;; *) exit 21 ;; esac ;; esac',
            'artifacts=""',
            'while [ $# -gt 0 ]; do case "$1" in --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done',
            'mkdir -p "$artifacts/results"',
            'cp "$FIXTURE_BDN_REPORT" "$artifacts/results/Rhino-report-full.json"',
        ].join('\n');
        Workspace.prependPath(join(workspace.root, '.bin'), { dotnet: stubDotnet });

        const baselineReport = join(workspace.root, 'report-base.json');
        const slowReport = join(workspace.root, 'report-slow.json');
        const excReport = join(workspace.root, 'report-exc.json');
        const allocReport = join(workspace.root, 'report-alloc.json');
        workspace.write({
            'report-base.json': bdnReport({ ns: 1000, alloc: 0, exceptions: 0 }),
            'report-slow.json': bdnReport({ ns: 1400, alloc: 0, exceptions: 0 }),
            'report-exc.json': bdnReport({ ns: 1000, alloc: 0, exceptions: 1 }),
            'report-alloc.json': bdnReport({ ns: 1000, alloc: 1, exceptions: 0 }),
        });

        const ledgerPath = join(workspace.root, 'benchmarks/ledger/decision.tsv');
        const baselinePath = Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'rhino', suite: 'Rhino', platform, arch });

        vi.stubEnv('FIXTURE_BDN_REPORT', baselineReport);
        const smoke = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench', configuration: 'smoke' });
        const proxy = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench', configuration: 'proxy' });

        const ungated = existsSync(baselinePath);
        const created = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench' });
        const baselineExists = existsSync(baselinePath);
        const updated = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench', configuration: 'update' });
        workspace.committed();
        const recorded = readFileSync(baselinePath, 'utf-8');
        const steady = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench' });

        vi.stubEnv('FIXTURE_BDN_REPORT', slowReport);
        const slowCheck = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench' }).catch((error: unknown) => error);
        const slowUpdate = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench', configuration: 'update' }).catch((error: unknown) => error);

        vi.stubEnv('FIXTURE_BDN_REPORT', excReport);
        const excCheck = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_BDN_REPORT', allocReport);
        const allocCheck = await workspace.execute(bench, { graph, project: 'Rhino', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        expect({
            smoke: smoke.success,
            proxy: proxy.success,
            ungated,
            created: created.success,
            baselineExists,
            updated: updated.success,
            steady: steady.success,
            slowCheck: refused(/floor-guard rejected benchmark run/u)(slowCheck),
            slowUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(slowUpdate),
            excCheck: refused(/zero-tolerance/u)(excCheck),
            allocCheck: refused(/zero-tolerance/u)(allocCheck),
            baselineUntouched: readFileSync(baselinePath, 'utf-8') === recorded,
            ledgerRecorded: readFileSync(ledgerPath, 'utf-8').includes('median-regression'),
        }).toStrictEqual({
            smoke: true,
            proxy: true,
            ungated: false,
            created: true,
            baselineExists: true,
            updated: true,
            steady: true,
            slowCheck: true,
            slowUpdate: true,
            excCheck: true,
            allocCheck: true,
            baselineUntouched: true,
            ledgerRecorded: true,
        });
    });
});
