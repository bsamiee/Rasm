import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { Comparison } from '@rasm/benchmark/comparison';
import { benchExecutor } from '@rasm/nx-swift/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Record, Schema } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(Comparison.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const project = 'MetalBenchmarks';
const packagePath = 'tests/benchmarks/swift';
const reportFile = 'reports/MetalBenchmarks.bench.json';
const graph = { nodes: { [project]: { name: project, type: 'lib', data: { root: 'tests/benchmarks/swift/Benchmarks/MetalBenchmarks', metadata: { host: 'metal' }, targets: { bench: { executor: '@rasm/nx-swift:bench' } } } } }, dependencies: { [project]: [] } } satisfies ProjectGraph;
const task = { graph, project, target: 'bench' };
const time = 'gpu_ns \n512\n768\n';
const refusal = 'refused: thermal state 3 is above nominal\nrefused: Low Power Mode is on\n';

const histogram = (metric: string, phase = 'timed') => `${phase}/Current_run.MetalBenchmarks.Renderer_4-passes-timed_2073600-pixels.${metric}.histogram.samples.tsv`;

const it = test.extend('measure', ({ workspace, benchmarks }) =>
    (files: Readonly<Record<string, string>>, { stdout = '', stderr = '', status = 0 } = {}) => {
        ['XCODE_XCCONFIG_FILE', 'MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'].forEach((variable) => {
            vi.stubEnv(variable, undefined);
        });
        workspace
            .write({ ...benchmarks, '.gitignore': `${benchmarks['.gitignore']}reports/\n`, [reportFile]: 'previous run', ...Record.mapKeys({ stdout, stderr, status: String(status), ...files }, (path) => join(packagePath, path)) })
            .commands({
                swift: `set -eu
case "$*" in
    -print-target-info) printf '%s\\n' '{"compilerVersion":"Swift fixture","target":{"unversionedTriple":"arm64-apple-macosx"},"paths":{"runtimeResourcePath":"/toolchain/swift"}}' ;;
    *" dump-package") printf '%s\\n' '{"platforms":[{"platformName":"macos","version":"27.0"}]}' ;;
    *" benchmark "*)
        while [[ $1 != --path ]]; do shift; done
        [[ ! -d $BENCHMARK_MODE ]] || cp -R "$BENCHMARK_MODE" "$2"
        case "$BENCHMARK_MODE" in
            timed) cat stdout; cat stderr >&2; exit "$(<status)" ;;
        esac ;;
    *) exit 64 ;;
esac`,
                system_profiler: `printf '%s\\n' '{"SPDisplaysDataType":[{"sppci_model":"Fixture GPU","sppci_cores":"12"}]}'`,
            })
            .nested(task)
            .committed();
        return workspace.capture(() => benchExecutor({ base: 'main', packagePath, outputPath: 'reports', target: project }, workspace.context(task)));
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { status: 0, stdout: refusal, stderr: '' },
    { status: 75, stdout: '', stderr: refusal },
])('reports every host refusal before interpreting exit $status, even with samples on disk', async (outcome, { measure, workspace }) => {
    await expect(measure({ [histogram('gpu_ns')]: time }, outcome)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', detail: 'timed benchmark run refused by its host', findings: ['thermal state 3 is above nominal', 'Low Power Mode is on'] } }] });
    expect(existsSync(join(workspace.root, reportFile))).toBe(false);
});

it('retains an ordinary process failure when no line starts with a refusal', async ({ measure }) => {
    await expect(measure({}, { status: 75, stderr: 'export refused: no space left\n' })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 75 } }] });
});

it.for([
    { source: 'failed case', stdout: 'The following benchmarks failed: \n\nMetalBenchmarks/Renderer/4-passes-timed/2073600-pixels\nWriting to report\n', finding: 'MetalBenchmarks/Renderer_4-passes-timed_2073600-pixels: failed in base-0-timed run' },
    { source: 'failed export', stdout: 'Failed to write to file samples.tsv [no space left on device]\n', finding: 'Failed to write to file samples.tsv [no space left on device]' },
])('refuses a successful launch reporting a $source', async ({ stdout, finding }, { measure }) => {
    await expect(measure({ [histogram('gpu_ns')]: time }, { stdout })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', detail: 'Swift benchmark run was incomplete', findings: [finding] } }] });
});

it.for([
    { source: 'no exports', files: {} },
    { source: 'throughput alone', files: { [histogram('throughput')]: 'Throughput (# / s) (#)\n100\n' } },
])('reports missing samples after three phases with $source', async ({ files }, { measure }) => {
    await expect(measure(files)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Missing', expected: 'histogramSamples exports' } }] });
});

it.for([
    { source: 'no samples', file: histogram('wallClock'), data: 'Time (wall clock) (ns)\n' },
    { source: 'a scaled header', file: histogram('mallocCountTotal', 'counted'), data: 'Malloc (total) (K)\n4\n' },
    { source: 'a hexadecimal count', file: histogram('mallocCountTotal', 'counted'), data: 'Malloc (total) \n0x190\n' },
    { source: 'a fractional count', file: histogram('mallocCountTotal', 'counted'), data: 'Malloc (total) \n4.5\n' },
    { source: 'a count label on GPU time', file: histogram('gpu_ns'), data: 'gpu_ns (#)\n512\n' },
])('names the undecodable histogram with $source', async ({ file, data }, { measure }) => {
    const undecodable = Schema.Struct({ subject: Schema.String.check(Schema.isPattern(new RegExp(RegExp.escape(file), 'v'))), reason: Schema.TaggedStruct('Undecodable', {}) });

    await expect(measure({ [file]: data })).rejects.toSatisfy(matchError(undecodable));
});

it.for([
    { source: 'a partial timing export', files: { [histogram('wallClock')]: 'Time (wall clock) (ns)\n512\n' }, fault: 'cpu_ns missing from timed export' },
    {
        source: 'a partial allocation export',
        files: { [histogram('mallocCountTotal', 'counted')]: 'Malloc (total) \n4\n' },
        fault: 'alloc_bytes missing from counted export; live_bytes missing from counted export; retain_count missing from counted export; release_count missing from counted export; retain_release_delta missing from counted export',
    },
    { source: 'a repeated metric', files: { [histogram('gpu_ns', 'counted')]: time, [histogram('gpu_ns')]: time }, fault: 'gpu_ns exported more than once, by counted, timed' },
])('attributes $source to the affected case in both builds', async ({ files, fault }, { measure }) => {
    await expect(measure(files)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Incomplete', findings: [`base Renderer_4-passes-timed_2073600-pixels: ${fault}`, `head Renderer_4-passes-timed_2073600-pixels: ${fault}`] } }] });
});

it('keeps raw GPU time and bytes with their distinct budgets when the instruction and allocation runs are empty', async ({ workspace, measure }) => {
    await expect(measure({ [histogram('gpu_ns')]: time, [histogram('gpu_peak_bytes')]: 'gpu_peak_bytes \n4096\n8192\n', [histogram('gpu_allocated_bytes')]: 'gpu_allocated_bytes \n1024\n2048\n' })).resolves.toStrictEqual({ success: true });

    const { base, head } = decodeReport(readFileSync(join(workspace.root, reportFile), 'utf-8'));

    expect([base?.host.gpu, base?.host.toolchain, head.host.gpu, head.host.toolchain]).toStrictEqual(['fixture-gpu-12-core', 'Swift fixture', 'fixture-gpu-12-core', 'Swift fixture']);

    [base, head].forEach((side) => {
        const entry = side?.benchmarks.find(({ name }) => name === 'Renderer_4-passes-timed_2073600-pixels');

        expect(entry?.metrics['gpu_ns']).toMatchObject({ budget: 'latency', unit: 'ns' });
        expect(entry?.metrics['gpu_ns']?.rounds).toContainEqual([512, 768]);
        expect(entry?.metrics['gpu_peak_bytes']).toMatchObject({ budget: 'ceiling', unit: 'bytes' });
        expect(entry?.metrics['gpu_peak_bytes']?.rounds).toContainEqual([4096, 8192]);
        expect(entry?.metrics['gpu_allocated_bytes']).toMatchObject({ budget: 'ceiling', unit: 'bytes' });
        expect(entry?.metrics['gpu_allocated_bytes']?.rounds).toContainEqual([1024, 2048]);
    });
});
