import { decodeBdnFullJson } from '@rasm/nx-dotnet/executors/bench/decode';
import { matchError } from '@rasm/testing-nx/match-error';
import { Array, Effect, Formatter } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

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
    unlabelledLaunches = false,
}: { readonly name?: string; readonly ns?: number; readonly alloc?: number; readonly exceptions?: number; readonly configuration?: string; readonly debuggerAttached?: boolean; readonly launchCount?: number; readonly unlabelledLaunches?: boolean } = {}) =>
    Formatter.formatJson({
        HostEnvironmentInfo: { HasAttachedDebugger: debuggerAttached, Configuration: configuration, PhysicalCoreCount: 16 },
        Benchmarks: [
            {
                FullName: name,
                DisplayInfo: `${name}: Job-random`,
                Statistics: { Mean: ns },
                Measurements: [
                    { IterationMode: 'Overhead', IterationStage: 'Actual', LaunchIndex: 1, IterationIndex: 1, Operations: 100, Nanoseconds: 5 },
                    { IterationMode: 'Workload', IterationStage: 'Warmup', LaunchIndex: 1, IterationIndex: 1, Operations: 100, Nanoseconds: 19 },
                    ...Array.makeBy(10, (index) => {
                        const operations = index + 1;
                        return {
                            IterationMode: 'Workload',
                            IterationStage: 'Actual',
                            LaunchIndex: unlabelledLaunches ? 0 : (index % launchCount) + 1,
                            IterationIndex: (unlabelledLaunches ? index % (10 / launchCount) : Math.floor(index / launchCount)) + 1,
                            Operations: operations,
                            Nanoseconds: (ns + (index % 3)) * operations,
                        };
                    }),
                ],
                Memory: { BytesAllocatedPerOperation: alloc, Gen0Collections: 0, Gen1Collections: 0, Gen2Collections: 0, TotalOperations: 100 },
                Metrics: [
                    { Value: alloc, Descriptor: { Id: 'Allocated Memory', Unit: 'B', TheGreaterTheBetter: false } },
                    { Value: exceptions, Descriptor: { Id: 'ExceptionFrequency', Unit: 'Count', TheGreaterTheBetter: false } },
                    { Value: 32, Descriptor: { Id: 'live_bytes', Unit: 'B', TheGreaterTheBetter: false } },
                    { Value: -64, Descriptor: { Id: 'footprint_growth_bytes', Unit: 'B', TheGreaterTheBetter: false } },
                    { Value: 128, Descriptor: { Id: 'footprint_bytes', Unit: 'B', TheGreaterTheBetter: false } },
                    { Value: 4096, Descriptor: { Id: 'resident_peak_bytes', Unit: 'B', TheGreaterTheBetter: false } },
                ],
            },
        ],
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('BDN full JSON decoder', () => {
    it('decodes Workload Actual measurements, Memory, and custom diagnoser metrics while refusing Debug or attached debugger runs', async () => {
        const suite = await Effect.runPromise(decodeBdnFullJson([{ file: 'a-report-full.json', text: bdnReport() }], { ecosystem: 'dotnet', suiteName: 'Rasm.Core.Benchmarks' }));
        const debugErr = await Effect.runPromise(decodeBdnFullJson([{ file: 'd.json', text: bdnReport({ configuration: 'Debug' }) }], { ecosystem: 'dotnet', suiteName: 'S' }).pipe(Effect.flip));
        const debuggerErr = await Effect.runPromise(decodeBdnFullJson([{ file: 'a.json', text: bdnReport({ debuggerAttached: true }) }], { ecosystem: 'dotnet', suiteName: 'S' }).pipe(Effect.flip));

        expect({
            identity: suite.benchmarks[0]?.name,
            wallCount: suite.benchmarks[0]?.metrics['wall_ns']?.samples.length,
            wallFirst: suite.benchmarks[0]?.metrics['wall_ns']?.samples[0],
            alloc: suite.benchmarks[0]?.metrics['alloc_bytes'],
            managedLive: suite.benchmarks[0]?.metrics['live_bytes'],
            footprintGrowth: suite.benchmarks[0]?.metrics['footprint_growth_bytes'],
            footprintPeak: suite.benchmarks[0]?.metrics['footprint_bytes'],
            residentPeak: suite.benchmarks[0]?.metrics['resident_peak_bytes'],
            duplicateAllocation: suite.benchmarks[0]?.metrics['Allocated Memory'],
            excBudget: suite.benchmarks[0]?.metrics['exceptions']?.budget,
            debugTag: debugErr.reason._tag,
            debuggerTag: debuggerErr.reason._tag,
        }).toStrictEqual({
            identity: KERNEL,
            wallCount: 10,
            wallFirst: 1000,
            alloc: { samples: [0], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            managedLive: { samples: [32], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            footprintGrowth: { samples: [-64], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            footprintPeak: { samples: [128], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            residentPeak: { samples: [4096], unit: 'bytes', budget: 'ceiling', polarity: 'lower', sampling: 'sampled' },
            duplicateAllocation: undefined,
            excBudget: 'zero-tolerance',
            debugTag: 'Refused',
            debuggerTag: 'Refused',
        });
    });

    it('joins iteration files and keeps companions aligned across interleaved launches', async () => {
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

    it('keeps package energy samples when CPU counts are unavailable', async () => {
        const energy = [250, 0, 125, 60, 35, 120, 30, 0, 110, 190];
        const companions = [{ file: 'result-samples-CpuCounterDiagnoser.json', text: Formatter.formatJson({ [KERNEL]: { series: { energy_nj: energy }, host: {} } }) }];
        const suite = await Effect.runPromise(decodeBdnFullJson([{ file: 'result-report-full.json', text: bdnReport(), companions }], { ecosystem: 'dotnet', suiteName: 'S' }));

        expect(suite.host?.pCoreRatio).toBeUndefined();
        expect(suite.benchmarks[0]?.metrics['energy_nj']).toStrictEqual({
            samples: energy, rounds: [energy], unit: 'nJ', budget: 'latency', polarity: 'lower', sampling: 'sampled',
        });
        expect(suite.benchmarks[0]?.metrics['cycles']).toBeUndefined();
        expect(suite.benchmarks[0]?.metrics['instructions']).toBeUndefined();
    });

    it.each([
        { runner: 'a separate process', unlabelledLaunches: false, wall: [[1000, 1002, 1001, 1000, 1002], [1001, 1000, 1002, 1001, 1000]] },
        { runner: 'an in-process toolchain', unlabelledLaunches: true, wall: [[1000, 1001, 1002, 1000, 1001], [1002, 1000, 1001, 1002, 1000]] },
    ])('keeps all timing launches and attributes diagnostic samples to the final launch in $runner', async ({ unlabelledLaunches, wall }) => {
        const cycles = [261, 263, 265, 267, 269];
        const instructions = [101, 103, 105, 107, 109];
        const companions = [{ file: 'result-samples-CpuCounterDiagnoser.json', text: Formatter.formatJson({ [KERNEL]: { launches: [5, 5], series: { cycles, instructions }, host: { p_core_ratio: 0.975 } } }) }];
        const suite = await Effect.runPromise(decodeBdnFullJson([{ file: 'result-report-full.json', text: bdnReport({ launchCount: 2, unlabelledLaunches }), companions }], { ecosystem: 'rhino', suiteName: 'Rhino' }));

        expect(suite).toMatchObject({
            host: { pCoreRatio: 0.975 },
            benchmarks: [
                {
                    name: KERNEL,
                    metrics: {
                        wall_ns: { rounds: wall },
                        cycles: { samples: cycles, rounds: [cycles] },
                        instructions: { samples: instructions, rounds: [instructions] },
                    },
                },
            ],
        });
    });

    it.each([
        ['unknown case', { moved: { series: { cycles: [1] }, host: {} } }, /no corresponding benchmark/v],
        ['incomplete series', { [KERNEL]: { series: { cycles: [1] }, host: {} } }, /expected 10 actual workload samples/v],
        ['unexpected launch sizes', { [KERNEL]: { launches: [5, 5], series: { cycles: [1, 2, 3, 4, 5] }, host: {} } }, /Declared launch sizes do not match/v],
        ['incomplete final launch series', { [KERNEL]: { launches: [4, 6], series: { cycles: [1] }, host: {} } }, /expected 6 actual workload samples for the final launch/v],
        ['exporter error', { [KERNEL]: { series: {}, host: {}, error: 'counter samples did not align' } }, /counter samples did not align/v],
        ['colliding metric', { [KERNEL]: { series: { wall_ns: Array.replicate(42, 10) }, host: {} } }, /metric ids repeat: wall_ns/v],
    ] as const)('refuses a companion with %s', async (_, raw, detail) => {
        const companions = [{ file: 'result-samples-CpuCounterDiagnoser.json', text: Formatter.formatJson(raw) }];
        const decoded = decodeBdnFullJson([{ file: 'result-report-full.json', text: bdnReport(), companions }], { ecosystem: 'rhino', suiteName: 'Rhino' });

        await expect(Effect.runPromise(decoded)).rejects.toSatisfy(matchError(detail));
    });
});
