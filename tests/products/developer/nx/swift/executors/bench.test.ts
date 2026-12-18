import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Effect, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('suite', async ({ installed, benchmarks }) => {
    const graph = await installed.write(benchmarks).graph(swiftPlugin);
    installed.commands({
        swift: `printf '%s|%s\\n' "$PWD" "$*" >> '${installed.root}/swift-args.log'
case "$1" in --version) printf '%s\\nTarget: arm64-apple-macosx27.2.0\\n' "\${BENCH_SWIFT_VERSION:-swift-driver version: 1.168.6 Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)}"; exit 0 ;; esac
out=""
while [ $# -gt 0 ]; do case "$1" in --path) out="$2"; shift 2 ;; *) shift ;; esac; done
[ -z "$out" ] && exit 0
mkdir -p "$out"
run="$out/Current_run.CoreBenchmarks.Basic_n=16"
case "$BENCHMARK_MODE" in
timed) [ -n "\${BENCH_REFUSAL:-}" ] && { printf 'refused: %s\\n' "$BENCH_REFUSAL" >&2; exit 3; }
    [ -n "\${BENCH_FAILED:-}" ] && printf 'The following benchmarks failed: \\n\\nCoreBenchmarks/%s\\nWriting to %s\\n' "$BENCH_FAILED" "$out"
    [ -n "\${BENCH_EXPORT_FAILURE:-}" ] && printf 'Failed to write to file %s [no space left on device]\\n' "$run.wallClock.histogram.samples.tsv"
    { printf 'Time (wall clock) (ns)\\n'; seq 1000 1019; } > "$run.wallClock.histogram.samples.tsv"
    { printf 'Throughput (# / s) (#)\\n'; seq 1 20; } > "$run.throughput.histogram.samples.tsv"
    { printf 'Time (CPU total) (ns)\\n'; seq 750 769; } > "$run.cpuTotal.histogram.samples.tsv"
    { printf '%s\\n' "\${BENCH_GPU_HEADER:-gpu_ns }"; seq 500 519; } > "$run.gpu_ns.histogram.samples.tsv"
    [ "\${BENCH_BASE_SUITE:-}" != "\${out##*/}" ] || for metric in wallClock cpuTotal; do cp "$run.$metric.histogram.samples.tsv" "$out/Current_run.PreviousBenchmarks.Basic_n=16.$metric.histogram.samples.tsv"; done ;;
smoke) { printf 'Time (wall clock) (ns)\\n'; seq 1000 "$((1000 + \${BENCH_EXTRA_SMOKE:-0}))"; } > "$run.wallClock.histogram.samples.tsv" ;;
counted) { printf '%s\\n' "\${BENCH_MALLOC_HEADER:-Malloc (total) }"; printf '%s\\n' "\${BENCH_ALLOC_COUNT:-400}"; } > "$run.mallocCountTotal.histogram.samples.tsv"
    { printf 'Malloc bytes \\n'; printf '8192\\n'; } > "$run.mallocBytesCount.histogram.samples.tsv"
    { printf 'Retained bytes \\n'; printf '0\\n'; } > "$run.memoryLeakedBytes.histogram.samples.tsv"
    for metric in retainCount releaseCount retainReleaseDelta; do printf '%s \\n0\\n' "$metric" > "$run.$metric.histogram.samples.tsv"; done ;;
instructions) { printf 'Instructions \\n'; seq 10000 10019; } > "$run.instructions.histogram.samples.tsv" ;;
esac
`,
    });
    return {
        graph,
        measured: (configuration?: string, overrides: Readonly<Record<string, unknown>> = {}, project = 'CoreBenchmarks') => installed.execute(bench, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) }, overrides),
        baselines: () => [...installed.files()].filter((file) => file.startsWith('tests/benchmarks/baselines/') && file.endsWith('/CoreBenchmarks.json')),
    };
});

describe(bench, () => {
    it('records a count baseline for the compiler under update, gating later runs on it and refusing a compiler it holds none for', async ({ installed, suite: { measured, baselines } }) => {
        const smoke = await measured('smoke');
        const unrecorded = baselines();
        const missing = await measured().catch((error: unknown) => error);
        const updated = await measured('update');
        installed.committed();
        const steady = await measured();
        vi.stubEnv('BENCH_SWIFT_VERSION', 'Apple Swift version 6.5');
        const upgraded = await measured().catch((error: unknown) => error);
        const [baseline = ''] = baselines();
        const stored = await Effect.runPromise(NxWorkspace.decode(Suite.Json, baseline)(readFileSync(join(installed.root, baseline), 'utf-8')));

        expect({
            runs: [smoke.success, unrecorded, matchError(/committed count baseline/v)(missing), updated.success, steady.success, matchError(/committed count baseline/v)(upgraded)],
            metrics: Record.map(stored.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}, ({ samples, rounds, unit }) => ({ first: samples[0], rounds: (rounds?.length ?? 0) > 1, unit })),
        }).toStrictEqual({
            runs: [true, [], true, true, true, true],
            metrics: {
                instructions: { first: 10_000, rounds: true, unit: undefined },
                alloc_count: { first: 400, rounds: true, unit: undefined },
                alloc_bytes: { first: 8192, rounds: true, unit: 'bytes' },
                live_bytes: { first: 0, rounds: true, unit: 'bytes' },
                retain_count: { first: 0, rounds: true, unit: undefined },
                release_count: { first: 0, rounds: true, unit: undefined },
                retain_release_delta: { first: 0, rounds: true, unit: undefined },
            },
        });
    });

    it.for([
        { case: 'a GPU export labelled as a count', configuration: 'paired', overrides: { baseRef: 'HEAD' }, variables: { BENCH_GPU_HEADER: 'gpu_ns (#)' }, refusal: /undecodable.*gpu_ns/v },
        { case: 'a run reporting an export it failed to write', configuration: 'paired', overrides: { baseRef: 'HEAD' }, variables: { BENCH_EXPORT_FAILURE: '1' }, refusal: /failed to write to file.*no space left on device/iv },
        { case: 'a hexadecimal allocation count', configuration: undefined, overrides: {}, variables: { BENCH_ALLOC_COUNT: '0x190' }, refusal: /undecodable.*mallocCountTotal/v },
        { case: 'an allocation count with a scale', configuration: undefined, overrides: {}, variables: { BENCH_MALLOC_HEADER: 'Malloc (total) (K)' }, refusal: /undecodable/v },
        { case: 'a target missing from the candidate run', configuration: 'paired', overrides: { baseRef: 'HEAD' }, variables: { BENCH_BASE_SUITE: 'base-1' }, refusal: /target disappeared from the candidate run.*PreviousBenchmarks/v },
        { case: 'a smoke case recording more than one iteration', configuration: 'smoke', overrides: {}, variables: { BENCH_EXTRA_SMOKE: '1' }, refusal: /must record one measured iteration/v },
        { case: 'a run its host refuses, naming the reason', configuration: 'paired', overrides: { baseRef: 'HEAD' }, variables: { BENCH_REFUSAL: 'host busy: thermal state 2, low power false' }, refusal: /refused by its host.*host busy/v },
        { case: 'a benchmark the run reports failed', configuration: 'paired', overrides: { baseRef: 'HEAD' }, variables: { BENCH_FAILED: 'Flaky (n: 4)' }, refusal: /Flaky_\(n:_4\).*failed in (?:base|head)-1 run/v },
        { case: 'an executable mode naming no executable', configuration: undefined, overrides: { mode: 'executable' }, variables: {}, refusal: /executable option/v },
    ])('refuses $case', async ({ configuration, overrides, variables, refusal }, { installed, suite: { measured } }) => {
        await measured('update');
        installed.committed();
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await expect(measured(configuration, overrides)).rejects.toSatisfy(matchError(refusal));
    });

    it('runs a companion executable in release from the folder of its package', async ({ installed, suite: { graph, measured } }) => {
        const { success } = await measured(undefined, {}, 'SmoothnessHost');
        const [folder, words = ''] = readFileSync(join(installed.root, 'swift-args.log'), 'utf-8').trim().split('\n').at(-1)?.split('|') ?? [];

        expect({ success, folder, words: words.split(' ').filter((word) => ['run', 'release', 'SmoothnessHost'].includes(word)) }).toStrictEqual({ success: true, folder: join(installed.root, graph.nodes['swift-benchmarks']?.data.root ?? ''), words: ['run', 'release', 'SmoothnessHost'] });
    });
});
