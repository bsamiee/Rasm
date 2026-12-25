import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Comparison } from '@rasm/benchmark/comparison';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '@rasm/test-nx-swift/xcode-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(Schema.fromJsonString(Comparison));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('suite', async ({ installed, benchmarks }) => {
    const graph = await installed.write(benchmarks).graph(swiftPlugin, { outputPath: 'reports' });
    const suite = { graph, project: 'CoreBenchmarks', target: 'bench' };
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
    { printf '%s\\n' "\${BENCH_GPU_HEADER:-gpu_ns }"; seq 500 519; } > "$run.gpu_ns.histogram.samples.tsv" ;;
counted) { printf '%s\\n' "\${BENCH_MALLOC_HEADER:-Malloc (total) }"; printf '%s\\n' "\${BENCH_ALLOC_COUNT:-400}"; } > "$run.mallocCountTotal.histogram.samples.tsv"
    { printf 'Malloc bytes \\n'; printf '8192\\n'; } > "$run.mallocBytesCount.histogram.samples.tsv"
    { printf 'Retained bytes \\n'; printf '0\\n'; } > "$run.memoryLeakedBytes.histogram.samples.tsv"
    for metric in retainCount releaseCount retainReleaseDelta; do printf '%s \\n0\\n' "$metric" > "$run.$metric.histogram.samples.tsv"; done ;;
instructions) { printf 'Instructions \\n'; seq 10000 10019; } > "$run.instructions.histogram.samples.tsv" ;;
esac
for metric in \${BENCH_OMITTED:-}; do rm -f "$run.$metric.histogram.samples.tsv"; done
case "\${BENCH_BASE_ONLY:-}\${out##*/}" in 1base-*) for file in "$run".*; do cp "$file" "$out/Current_run.PreviousBenchmarks.Basic_n=16.\${file#"$run".}"; done ;; esac
`,
    });
    installed.nested(suite);
    return {
        graph,
        sha: () => installed.committed()('rev-parse', 'HEAD').toString().trim(),
        measured: (overrides: Readonly<Record<string, unknown>> = {}, project = suite.project) => installed.execute(bench, { ...suite, project }, overrides),
        report: async () => {
            const { outputDir } = await installed.targetOptions(bench.options, suite);
            return decodeReport(readFileSync(join(installed.root, Option.fromUndefinedOr(outputDir).pipe(Option.getOrThrow), `${suite.project}.bench.json`), 'utf-8'));
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(bench, () => {
    it('measures instruction, allocation, and timing phases in every round of the merge base and the workspace, reporting the base commit', async ({ suite: { sha, measured, report } }) => {
        const commit = sha();
        const { success } = await measured();
        const { base, head } = await report();

        expect({ success, commit: base?.host.commit, metrics: [base, head].map((side) => Record.keys(side?.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}).toSorted()) }).toStrictEqual({
            success: true,
            commit,
            metrics: Array.from({ length: 2 }, () => ['alloc_bytes', 'alloc_count', 'cpu_ns', 'gpu_ns', 'instructions', 'live_bytes', 'release_count', 'retain_count', 'retain_release_delta', 'wall_ns']),
        });
    });

    it('accepts a case measured in one phase by its own metrics alone', async ({ installed, suite: { measured, report } }) => {
        installed.committed();
        vi.stubEnv('BENCH_OMITTED', 'instructions mallocCountTotal mallocBytesCount memoryLeakedBytes retainCount releaseCount retainReleaseDelta wallClock cpuTotal');

        const { success } = await measured();
        const { base, head } = await report();

        expect({ success, metrics: [base, head].map((side) => side?.benchmarks.map(({ metrics }) => Record.keys(metrics))) }).toStrictEqual({ success: true, metrics: [[['gpu_ns']], [['gpu_ns']]] });
    });

    it('compiles both sides at the optimization apps are released with', async ({ installed, suite: { measured } }) => {
        installed.write({ 'shared.xcconfig': 'SWIFT_OPTIMIZATION_LEVEL[config=Debug] = -Onone\nSWIFT_OPTIMIZATION_LEVEL[config=Release] = -Osize\n' }).committed();
        vi.stubEnv('XCODE_XCCONFIG_FILE', 'shared.xcconfig');

        const { success } = await measured();
        const builds = readFileSync(join(installed.root, 'swift-args.log'), 'utf-8')
            .split('\n')
            .filter((line) => line.includes('|package '));

        expect({ success, sides: new Set(builds.map((line) => line.split('|')[0])).size, levels: new Set(builds.map((line) => /-Xswiftc (?<level>\S+) benchmark/v.exec(line)?.groups?.['level'])) }).toStrictEqual({ success: true, sides: 2, levels: new Set(['-Osize']) });
    });

    it.for([
        { case: 'a phase holding one of its metrics and lacking another', overrides: {}, variables: { BENCH_OMITTED: 'cpuTotal' }, refusal: /cpu_ns missing from base-0-timed export/v },
        { case: 'a GPU export labelled as a count', overrides: {}, variables: { BENCH_GPU_HEADER: 'gpu_ns (#)' }, refusal: /gpu_ns.*undecodable/v },
        { case: 'a run reporting an export it failed to write', overrides: {}, variables: { BENCH_EXPORT_FAILURE: '1' }, refusal: /failed to write to file.*no space left on device/iv },
        { case: 'a hexadecimal allocation count', overrides: {}, variables: { BENCH_ALLOC_COUNT: '0x190' }, refusal: /mallocCountTotal.*undecodable/v },
        { case: 'an allocation count with a scale', overrides: {}, variables: { BENCH_MALLOC_HEADER: 'Malloc (total) (K)' }, refusal: /undecodable/v },
        { case: 'a target the merge base measures and the workspace dropped', overrides: {}, variables: { BENCH_BASE_ONLY: '1' }, refusal: /dropped from the head.*PreviousBenchmarks/v },
        { case: 'a run its host refuses, naming the reason', overrides: {}, variables: { BENCH_REFUSAL: 'host busy: thermal state 2, low power false' }, refusal: /refused by its host.*host busy/v },
        { case: 'a benchmark the run reports failed', overrides: {}, variables: { BENCH_FAILED: 'Flaky (n: 4)' }, refusal: /Flaky_\(n:_4\).*failed in base-0-timed run/v },
        { case: 'an executable mode naming no executable', overrides: { mode: 'executable' }, variables: {}, refusal: /executable option/v },
    ])('refuses $case', async ({ overrides, variables, refusal }, { installed, suite: { measured } }) => {
        installed.committed();
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await expect(measured(overrides)).rejects.toSatisfy(matchError(refusal));
    });

    it('runs a companion executable in release from the folder of its package', async ({ installed, suite: { graph, measured } }) => {
        const { success } = await measured({}, 'SmoothnessHost');
        const [folder, words = ''] = readFileSync(join(installed.root, 'swift-args.log'), 'utf-8').trim().split('\n').at(-1)?.split('|') ?? [];

        expect({ success, folder, words: words.split(' ').filter((word) => ['run', 'release', 'SmoothnessHost'].includes(word)) }).toStrictEqual({ success: true, folder: join(installed.root, graph.nodes['swift-benchmarks']?.data.root ?? ''), words: ['run', 'release', 'SmoothnessHost'] });
    });
});
