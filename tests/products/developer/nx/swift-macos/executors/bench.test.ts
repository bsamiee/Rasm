import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { Comparison } from '@rasm/benchmark/comparison';
import swiftPlugin from '@rasm/nx-swift';
import { benchExecutor } from '@rasm/nx-swift/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/installed';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(Comparison.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const test = it.extend('suite', async ({ installed, benchmarks }) => {
    ['XCODE_XCCONFIG_FILE', 'MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED', 'BENCHMARK_MODE', 'BENCH_BASE_ONLY'].forEach((variable) => {
        vi.stubEnv(variable, undefined);
    });
    const graph = await installed.write(benchmarks).graph(swiftPlugin, { outputPath: 'reports' });
    const suite = { graph, project: 'CoreBenchmarks', target: 'bench' };
    const log = join(installed.root, 'swift-args.log');
    installed.commands({
        swift: `case "$* " in "run "*|"package "*" benchmark "*) ;; *) PATH="\${PATH#*"\${0%/*}:"}" exec swift "$@" ;; esac
{ printf '%s\\000' "$PWD" "$BENCHMARK_MODE" "$@"; printf '\\n'; } >> '${log}'
out=""
while [ $# -gt 0 ]; do case "$1" in --path) out="$2"; shift 2 ;; *) shift ;; esac; done
[ -z "$out" ] && exit 0
mkdir -p "$out"
run="$out/Current_run.CoreBenchmarks.Basic_n=16"
case "$BENCHMARK_MODE" in
timed)
    { printf 'Time (wall clock) (ns)\\n'; seq 1000 1019; } > "$run.wallClock.histogram.samples.tsv"
    { printf 'Throughput (# / s) (#)\\n'; seq 1 20; } > "$run.throughput.histogram.samples.tsv"
    { printf 'Time (total CPU) (ns)\\n'; seq 750 769; } > "$run.cpuTotal.histogram.samples.tsv"
    { printf '%s\\n' 'gpu_ns '; seq 500 519; } > "$run.gpu_ns.histogram.samples.tsv" ;;
counted) { printf '%s\\n' 'Malloc (total) '; printf '%s\\n' '400'; } > "$run.mallocCountTotal.histogram.samples.tsv"
    { printf 'Malloc (bytes total) \\n'; printf '8192\\n'; } > "$run.mallocBytesCount.histogram.samples.tsv"
    { printf 'Malloc / free Δ (bytes) \\n'; printf '0\\n'; } > "$run.memoryLeakedBytes.histogram.samples.tsv"
    for metric in retainCount releaseCount retainReleaseDelta; do printf '%s \\n0\\n' "$metric" > "$run.$metric.histogram.samples.tsv"; done ;;
instructions) { printf 'Instructions \\n'; seq 10000 10019; } > "$run.instructions.histogram.samples.tsv" ;;
esac
case "\${BENCH_BASE_ONLY:-}$out" in 1*/base-*) for file in "$run".*; do cp "$file" "$out/Current_run.PreviousBenchmarks.Basic_n=16.\${file#"$run".}"; done ;; esac
`,
    });
    installed.nested(suite);
    return {
        calls: () =>
            readFileSync(log, 'utf-8')
                .split('\0\n')
                .slice(0, -1)
                .map((row) => {
                    const [folder = '', mode = '', ...args] = row.split('\0');
                    const values = (flag: string) => args.filter((_, index) => args[index - 1] === flag);
                    return { folder, mode, args, values };
                }),
        sha: () => installed.committed()('rev-parse', 'HEAD').toString().trim(),
        measured: (overrides: Readonly<Record<string, unknown>> = {}, project = suite.project) => installed.execute(benchExecutor, { ...suite, project }, overrides),
        report: async () => {
            const { outputPath } = await installed.targetOptions(benchExecutor.options, suite);
            return decodeReport(readFileSync(join(installed.root, Option.fromUndefinedOr(outputPath).pipe(Option.getOrThrow), `${suite.project}.bench.json`), 'utf-8'));
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(benchExecutor, () => {
    test('alternates the two checkouts and keeps each phase in its own product and export directories', async ({ installed, suite: { sha, measured, report, calls } }) => {
        const commit = sha();
        const { success } = await measured({ __unparsed__: ['--filter', 'Basic n=16'] });
        const { base, head } = await report();

        const rounds = calls().map(({ folder, args, mode, values }) => {
            const side = folder === join(installed.root, 'tests/benchmarks/swift') ? 'head' : 'base';
            const scratch = resolve(folder, '../../../.cache/swiftpm/tests/benchmarks/swift');

            expect(values('--scratch-path')).toStrictEqual([join(scratch, mode === 'counted' ? '.build-AllocationCounting' : '.build')]);
            expect(values('--target')).toStrictEqual(['CoreBenchmarks']);
            expect(values('--filter')).toStrictEqual(['Basic n=16']);
            expect(values('--format')).toStrictEqual(['histogramSamples']);
            expect(values('--time-units')).toStrictEqual(['nanoseconds']);
            expect(args).not.toContain('--allocation-stacks');

            return { side, mode, traits: values('--traits'), paths: values('--path').map((path) => path.split('/').slice(-2).join('/')) };
        });
        const pairs = head.benchmarks[0]?.metrics['wall_ns']?.rounds.length ?? 0;

        expect(pairs).toBeGreaterThanOrEqual(6);
        expect(base?.host.toolchain).toBe(head.host.toolchain);
        expect(rounds).toStrictEqual(
            Array.from({ length: pairs }, (_, pair) =>
                (pair % 2 === 0 ? ['base', 'head'] : ['head', 'base']).flatMap((side) => [
                    { side, mode: 'instructions', traits: [], paths: [`${side}-${pair}/instructions`] },
                    { side, mode: 'counted', traits: ['AllocationCounting'], paths: [`${side}-${pair}/counted`] },
                    { side, mode: 'timed', traits: [], paths: [`${side}-${pair}/timed`] },
                ]),
            ).flat(),
        );
        expect([base, head].flatMap((side) => Record.values(side?.benchmarks[0]?.metrics ?? {})).every(({ rounds: series }) => series.length === pairs)).toBe(true);

        expect({ success, commit: base?.host.commit, metrics: [base, head].map((side) => Record.keys(side?.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}).toSorted()) }).toStrictEqual({
            success: true,
            commit,
            metrics: Array.from({ length: 2 }, () => ['alloc_bytes', 'alloc_count', 'cpu_ns', 'gpu_ns', 'instructions', 'live_bytes', 'release_count', 'retain_count', 'retain_release_delta', 'wall_ns']),
        });
    });

    test('collects allocation stacks in the counted tree without exporting timing measurements', async ({ installed, suite: { measured, calls } }) => {
        await expect(measured({ mode: 'stacks' })).resolves.toStrictEqual({ success: true });

        expect(calls().map(({ args, mode, values }) => ({ mode, traits: values('--traits'), scratch: values('--scratch-path'), options: args.slice(args.indexOf('benchmark')) }))).toStrictEqual([
            { mode: 'counted', traits: ['AllocationCounting'], scratch: [join(installed.root, '.cache/swiftpm/tests/benchmarks/swift/.build-AllocationCounting')], options: ['benchmark', '--allocation-stacks', '--target', 'CoreBenchmarks'] },
        ]);
    });

    test('uses the same release optimization and each checkout’s own deployment target', async ({ installed, suite: { measured, calls } }) => {
        installed.write({ 'shared.xcconfig': 'SWIFT_OPTIMIZATION_LEVEL[config=Debug] = -Onone\nSWIFT_OPTIMIZATION_LEVEL[config=Release] = -Osize\n' }).committed();
        const manifest = 'tests/benchmarks/swift/Package.swift';
        installed.write({ [manifest]: readFileSync(join(installed.root, manifest), 'utf-8').replace('.macOS(.v27)', '.macOS("27.1")') });
        vi.stubEnv('XCODE_XCCONFIG_FILE', 'shared.xcconfig');

        const { success } = await measured();
        const builds = calls();

        expect(success).toBe(true);
        expect(new Set(builds.map(({ folder }) => folder)).size).toBe(2);

        builds.forEach(({ folder, values }) => {
            expect(values('-Xswiftc')).toStrictEqual(['-Osize']);
            expect(values('--triple')).toStrictEqual([expect.stringMatching(folder === join(installed.root, 'tests/benchmarks/swift') ? /-apple-macosx?27\.1$/v : /-apple-macosx?27\.0$/v)]);
        });
    });

    test.for([
        { case: 'a target the merge base measures and the workspace dropped', overrides: {}, variables: { BENCH_BASE_ONLY: '1' }, refusal: /dropped from the head.*PreviousBenchmarks/v },
        { case: 'an executable mode naming no executable', overrides: { mode: 'executable' }, variables: {}, refusal: /executable option/v },
    ])('refuses $case', async ({ overrides, variables, refusal }, { installed, suite: { measured } }) => {
        installed.committed();
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await expect(measured(overrides)).rejects.toSatisfy(matchError(refusal));
    });

    test('runs a companion executable in release from the folder of its package', async ({ installed, suite: { measured, calls } }) => {
        const { success } = await measured({}, 'SmoothnessHost');

        expect(success).toBe(true);
        expect(calls().map(({ folder, args, mode }) => ({ folder, mode, command: args[0], product: args.slice(-3) }))).toStrictEqual([{ folder: join(installed.root, 'tests/benchmarks/swift'), mode: '', command: 'run', product: ['-c', 'release', 'SmoothnessHost'] }]);
    });
});
