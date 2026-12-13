import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import blender from '@rasm/nx-blender';
import { decodeBlenderBenchmark } from '@rasm/nx-blender/executors/test-host/decode';
import { testHost } from '@rasm/nx-blender/executors/test-host/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    platform: 'darwin' as const,
    arch: 'arm64' as const,
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}', testSupport: 'tests/support/python/blender_host', artifactsPath: '.artifacts/blender', suites: { 'tests/benchmarks/python/blender/darkroom': { manifest: 'products/apps/blender/darkroom/blender_manifest.toml', ui: true as const } } };
const BENCH_VERDICT = { blender_version: '5.4.0', blender_build_hash: '51d3ae372f', ru_maxrss_bytes: 1_048_576, phys_footprint_bytes: 2_097_152, instructions: 500_000, pcore_ratio: 0.99 };

const MANIFEST = (id: string, version: string, extra = '') => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\n${extra}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const packArchive = async (workspace: Workspace, archive: string, manifestText: string) => {
    const destination = join(workspace.root, archive);
    mkdirSync(dirname(destination), { recursive: true });
    const bytes = await Stream.fromIterable([Zip.file('blender_manifest.toml', new TextEncoder().encode(manifestText))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
    writeFileSync(destination, bytes);
};

const setupSuite = async (workspace: Workspace) => {
    workspace.install(PLUGIN_MANIFEST).write({
        '.gitignore': 'node_modules\n.bin\n.artifacts\n',
        'libs/python/blender/uv.lock': 'version = 1\n',
        'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/products/apps/blender/*", "../../../tests/benchmarks/python/blender/*", "../../../tests/support/python/blender_host"]\n',
        'tests/support/python/blender_host/project.json': '{ "name": "rasm-blender-host" }',
        'tests/support/python/blender_host/pyproject.toml': '[project]\nname = "rasm-blender-host"\nversion = "0.1.0"\n[project.scripts]\nrasm-blender-pytest = "rasm.blender_host.runner:main"\n',
        'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '1.2.3'),
        'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
        'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
        'tests/products/apps/blender/darkroom/test_alpha.py': 'def test_alpha(): pass\n',
        'tests/benchmarks/python/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-bench-darkroom"\nversion = "0.1.0"\ndependencies = ["rasm-blender-host"]\n',
        'tests/benchmarks/python/blender/darkroom/bench_alpha.py': 'def test_bench_alpha(benchmark): pass\n',
    });
    await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3.zip', MANIFEST('darkroom', '1.2.3'));
};

const benchUvScript = (samples: readonly number[], dump?: string, pCoreRatio = BENCH_VERDICT.pcore_ratio) =>
    [
        'xml=""; artifacts=""; bench=""; mode=""; gpu=""; cycles="0"; disabled="0"',
        'args="$*"',
        'while [ $# -gt 0 ]; do case "$1" in',
        '  --junitxml) xml="$2"; shift 2 ;;',
        '  --artifacts) artifacts="$2"; shift 2 ;;',
        '  --benchmark-json) bench="$2"; shift 2 ;;',
        '  --mode) mode="$2"; shift 2 ;;',
        '  --gpu-backend) gpu="$2"; shift 2 ;;',
        '  --debug-cycles) cycles="1"; shift ;;',
        '  --benchmark-disable) disabled="1"; shift ;;',
        '  *) shift ;;',
        'esac; done',
        'mkdir -p "$artifacts"',
        `printf '%s' '${Formatter.formatJson({ ...BENCH_VERDICT, pcore_ratio: pCoreRatio })}' > "$artifacts/session-exit.json"`,
        String.raw`printf '{"cycles_log":[{"render_time_no_sync_s":0.42,"avg_time_per_sample_s":0.01,"peak_bytes":134742016}]}' > "$artifacts/metrics.json"`,
        'printf \'<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="test_bench_alpha"/></testsuite>\' > "$xml"',
        `[ "$disabled" = "0" ] && [ -n "$bench" ] && printf '{"benchmarks":[{"name":"test_bench_alpha","stats":{"data":[${samples.join(',')}]},"extra_info":{"digest":"deadbeef"}}]}' > "$bench"`,
        'true',
        ...(dump === undefined ? [] : [`printf '%s|%s|%s|%s|%s\\n' "$mode" "$gpu" "$cycles" "$disabled" "$args" > "${dump}"`]),
    ].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:test-host', () => {
    it('runs rasm-blender-pytest via uv, verifies session-exit.json and JUnit XML, and forwards archive, mode, and blenderBin', async ({ workspace }) => {
        const dump = join(workspace.root, 'invoked.txt');
        const uv = [
            'xml=""; artifacts=""; mode=""; bin=""; archive=""',
            'args="$*"',
            'while [ $# -gt 0 ]; do case "$1" in',
            '  --junitxml) xml="$2"; shift 2 ;;',
            '  --artifacts) artifacts="$2"; shift 2 ;;',
            '  --mode) mode="$2"; shift 2 ;;',
            '  --blender-bin) bin="$2"; shift 2 ;;',
            '  --archive) archive="$2"; shift 2 ;;',
            '  *) shift ;;',
            'esac; done',
            'mkdir -p "$artifacts"',
            'printf \'{"status":"passed"}\' > "$artifacts/session-exit.json"',
            'cat > "$xml" <<\'XML\'',
            '<?xml version="1.0" encoding="utf-8"?>',
            '<testsuites><testsuite name="pytest" tests="2" skipped="0" failures="0" errors="0">',
            '<testcase classname="test_alpha" name="test_one"/>',
            '<testcase classname="test_alpha" name="test_two"/>',
            '</testsuite></testsuites>',
            'XML',
            `printf '%s|%s|%s|%s\\n' "$mode" "$bin" "$archive" "$args" > "${dump}"`,
        ].join('\n');
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });

        const result = await workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' }, { blenderBin: '/opt/blender/bin/blender' });
        const [mode, bin, archive, args] = readFileSync(dump, 'utf-8').trim().split('|');

        expect(result).toStrictEqual({ success: true });
        expect([mode, bin, archive]).toStrictEqual(['headless', '/opt/blender/bin/blender', join(workspace.root, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3.zip')]);
        expect(args).toContain('--package rasm-darkroom-tests');
        expect(args).toContain('rasm-blender-pytest');
    });

    it('supports ui configuration and bare <testsuite> JUnit XML', async ({ workspace }) => {
        const dump = join(workspace.root, 'probe.txt');
        const uv = [
            'xml=""; artifacts=""; mode=""',
            'while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; --artifacts) artifacts="$2"; shift 2 ;; --mode) mode="$2"; shift 2 ;; *) shift ;; esac; done',
            'mkdir -p "$artifacts"',
            'printf \'{"status":"passed"}\' > "$artifacts/session-exit.json"',
            'printf \'<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="test_ui"/></testsuite>\' > "$xml"',
            `printf '%s\\n' "$mode" > "${dump}"`,
        ].join('\n');
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'libs/python/blender/uv.lock': 'version = 1\n',
            'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../tests/libs/python/blender/*", "../../../tests/support/python/blender_host"]\n',
            'tests/support/python/blender_host/project.json': '{ "name": "rasm-blender-host" }',
            'tests/support/python/blender_host/pyproject.toml': '[project]\nname = "rasm-blender-host"\nversion = "0.1.0"\n[project.scripts]\nrasm-blender-pytest = "rasm.blender_host.runner:main"\n',
            'tests/libs/python/blender/extension/blender_manifest.toml': MANIFEST('probe_ext', '1.0.0'),
            'tests/libs/python/blender/extension/pyproject.toml': '[project]\nname = "probe-tests"\nversion = "0.1.0"\n',
            'tests/libs/python/blender/extension/test_basic.py': 'import pytest\n\n@pytest.mark.blender_ui\ndef test_ui(): pass\n',
        });
        await packArchive(workspace, '.artifacts/blender/probe-tests/probe_ext-1.0.0.zip', MANIFEST('probe_ext', '1.0.0'));
        const graph = await workspace.graph(blender, {
            ...SETTINGS,
            suites: { 'tests/libs/python/blender/extension': { manifest: 'tests/libs/python/blender/extension/blender_manifest.toml', ui: true } },
        });
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });

        await workspace.execute(testHost, { graph, project: 'probe-tests', target: 'test-host', configuration: 'ui' });

        expect(readFileSync(dump, 'utf-8').trim()).toBe('ui');
    });

    it('refuses build output holding an older version and ignores hidden temporary zip files', async ({ workspace }) => {
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'libs/python/blender/uv.lock': 'version = 1\n',
            'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/products/apps/blender/*", "../../../tests/support/python/blender_host"]\n',
            'tests/support/python/blender_host/project.json': '{ "name": "rasm-blender-host" }',
            'tests/support/python/blender_host/pyproject.toml': '[project]\nname = "rasm-blender-host"\nversion = "0.1.0"\n[project.scripts]\nrasm-blender-pytest = "rasm.blender_host.runner:main"\n',
            'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '1.2.3'),
            'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
            'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
            'tests/products/apps/blender/darkroom/test_alpha.py': 'def test_a(): pass\n',
            '.artifacts/blender/rasm-darkroom/.darkroom-1.2.3.zip': 'unfinished temporary archive',
        });
        await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.2.zip', MANIFEST('darkroom', '1.2.2'));
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow('rasm-darkroom-tests:test-host: missing (built platform archive)');
    });

    it('refuses multiple matching archives for the same host platform', async ({ workspace }) => {
        await setupSuite(workspace);
        await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3-macos_arm64.zip', MANIFEST('darkroom', '1.2.3', 'platforms = ["macos-arm64"]\n'));
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow(/^rasm-darkroom-tests:test-host: ambiguous \(.*darkroom-1\.2\.3\.zip/u);
    });

    it.for([
        {
            reason: 'missing session-exit.json',
            script: 'xml=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done; printf \'<testsuite tests="2" skipped="0" failures="0" errors="0"/>\' > "$xml"',
            pattern: /^rasm-darkroom-tests:test-host: missing \(.*session-exit\.json\)$/u,
        },
        {
            reason: 'missing pytest.xml',
            script: 'artifacts=""; while [ $# -gt 0 ]; do case "$1" in --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done; mkdir -p "$artifacts"; printf \'{}\' > "$artifacts/session-exit.json"',
            pattern: /^rasm-darkroom-tests:test-host: missing \(.*pytest\.xml\)$/u,
        },
        {
            reason: 'skipped case in JUnit XML',
            script: 'xml=""; artifacts=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done; mkdir -p "$artifacts"; printf \'{}\' > "$artifacts/session-exit.json"; printf \'<testsuite tests="2" skipped="1" failures="0" errors="0"/>\' > "$xml"',
            pattern: /pytest\.xml: refused \(tests=2 skipped=1 failures=0 errors=0\)$/u,
        },
        {
            reason: 'zero executed tests in JUnit XML',
            script: 'xml=""; artifacts=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; --artifacts) artifacts="$2"; shift 2 ;; *) shift ;; esac; done; mkdir -p "$artifacts"; printf \'{}\' > "$artifacts/session-exit.json"; printf \'<testsuite tests="0" skipped="0" failures="0" errors="0"/>\' > "$xml"',
            pattern: /pytest\.xml: refused \(tests=0 skipped=0 failures=0 errors=0\)$/u,
        },
    ])('refuses run with $reason', async ({ script, pattern }, { workspace }) => {
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: script });

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow(pattern);
    });

    it('decodes Blender pytest-benchmark JSON, session-exit.json counters, and structured Cycles telemetry into canonical Suite', async () => {
        const suite = await decodeBlenderBenchmark({
            benchmarkText: Formatter.formatJson({
                benchmarks: [{ name: 'test_mesh_eval', stats: { data: [0.01, 0.011, 0.012] }, extra_info: { digest: 'abc123', allocs: 0 } }],
            }),
            verdictText: Formatter.formatJson({ ...BENCH_VERDICT, pcore_ratio: 0.92, energy_nj: 42_000 }),
            metricsText: Formatter.formatJson({ cycles_log: [{ render_time_no_sync_s: 1.25, avg_time_per_sample_s: 0.02, peak_bytes: 268_959_744 }] }),
            suiteName: 'darkroom',
            subject: 'benchmark.json',
            gpu: 'metal',
        }).pipe(Effect.runPromise);

        expect({
            ecosystem: suite.ecosystem,
            gpu: suite.host?.gpu,
            pCoreRatio: suite.host?.pCoreRatio,
            runtimeFlags: suite.host?.runtimeFlags,
            wall: suite.benchmarks[0]?.metrics['wall_ns']?.samples,
            allocBudget: suite.benchmarks[0]?.metrics['allocs']?.budget,
            digest: suite.benchmarks[0]?.digest,
            sessionName: suite.benchmarks[1]?.name,
            cyclesRender: suite.benchmarks[1]?.metrics['cycles_render_time_no_sync_s']?.samples,
            cyclesPeak: suite.benchmarks[1]?.metrics['cycles_peak_bytes']?.samples,
            instructionsBudget: suite.benchmarks[1]?.metrics['instructions']?.budget,
        }).toStrictEqual({
            ecosystem: 'blender',
            gpu: 'metal',
            pCoreRatio: 0.92,
            runtimeFlags: [`blender_version=${BENCH_VERDICT.blender_version}`, `blender_build_hash=${BENCH_VERDICT.blender_build_hash}`],
            wall: [10_000_000, 11_000_000, 12_000_000],
            allocBudget: 'zero-tolerance',
            digest: 'abc123',
            sessionName: '__session__',
            cyclesRender: [1.25],
            cyclesPeak: [268_959_744],
            instructionsBudget: 'instructions',
        });
    });

    it('retains benchmark discovery when a viewport run requests an explicit marker', async ({ workspace }) => {
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        const dump = join(workspace.root, 'viewport.txt');
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: benchUvScript([0.01], dump) });

        await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'viewport' }, { smoke: true, __unparsed__: ['-m', 'blender_ui'] });
        const invocation = readFileSync(dump, 'utf-8').trim().split('|');

        expect(invocation.slice(0, 2)).toStrictEqual(['viewport', 'metal']);
        expect(invocation[4]).toContain('-o python_files=bench_*.py');
        expect(invocation[4]).toContain('-m blender_ui');
    });

    it('records the first gated run as a GPU-keyed baseline, gates regressions via Policy, appends TSV ledger, and skips gating in smoke mode', async ({ workspace }) => {
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        const dump = join(workspace.root, 'gpu.txt');
        const fast = Array.from({ length: 15 }, (_, index) => 0.01 + index * 0.0001);
        const slow = Array.from({ length: 15 }, (_, index) => 0.03 + index * 0.0001);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: benchUvScript(fast, dump) });

        const filtered = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'update' }, { __unparsed__: ['-k', 'alpha'] }).catch((error: unknown) => error);
        const created = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' });
        const baselineFile = join(workspace.root, 'tests/benchmarks/baselines/blender/darwin-arm64-metal/rasm-bench-darkroom.json');
        const baselineExists = existsSync(baselineFile);

        const updated = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' }, { updateBaseline: true });
        const [mode, gpu, cycles, disabled, args] = readFileSync(dump, 'utf-8').trim().split('|');
        const ledger = 'tests/benchmarks/ledger/decision.tsv';
        workspace.committed();
        const passed = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' });
        const ledgerHasBench = readFileSync(join(workspace.root, ledger), 'utf-8').includes('test_bench_alpha');

        expect({
            filtered: refused(/not a partial one/u)(filtered),
            created,
            baselineExists,
            packageSelected: args?.includes('--package rasm-bench-darkroom'),
            benchmarkSamples: args?.includes('--benchmark-json '),
            benchmarkDiscovery: args?.includes('-o python_files=bench_*.py'),
            updated,
            invoked: [mode, gpu, cycles, disabled],
            passed,
            ledgerHasBench,
        }).toStrictEqual({
            filtered: true,
            created: { success: true },
            baselineExists: true,
            packageSelected: true,
            benchmarkSamples: true,
            benchmarkDiscovery: true,
            updated: { success: true },
            invoked: ['bench', 'metal', '1', '0'],
            passed: { success: true },
            ledgerHasBench: true,
        });

        Workspace.prependPath(join(workspace.root, '.bin'), { uv: benchUvScript(fast, undefined, 0.97) });

        await expect(workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' })).rejects.toSatisfy(refused(/P-core residency below 98%/u));
        await expect(workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' }, { updateBaseline: true })).rejects.toSatisfy(refused(/P-core residency below 98%/u));

        const committed = readFileSync(baselineFile, 'utf-8');
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: benchUvScript(slow) });

        const regressed = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' }).catch((error: unknown) => error);
        const ledgerRejected = readFileSync(join(workspace.root, ledger), 'utf-8').includes('revert\tblender\tmedian-regression');

        const loosened = await decodeBlenderBenchmark({
            benchmarkText: Formatter.formatJson({ benchmarks: [{ name: 'test_bench_alpha', stats: { data: slow }, extra_info: { digest: 'deadbeef' } }] }),
            verdictText: Formatter.formatJson(BENCH_VERDICT),
            metricsText: '{"cycles_log":[{"render_time_no_sync_s":0.42,"avg_time_per_sample_s":0.01,"peak_bytes":134742016}]}',
            suiteName: 'rasm-bench-darkroom',
            subject: 'benchmark.json',
            gpu: 'metal',
        }).pipe(Effect.runPromise);
        writeFileSync(baselineFile, loosened.encode());
        const updateRejected = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'gpu' }, { updateBaseline: true }).catch((error: unknown) => error);
        const baselineHeld = readFileSync(baselineFile, 'utf-8') === loosened.encode();
        writeFileSync(baselineFile, committed);

        const smoked = await workspace.execute(testHost, { graph, project: 'rasm-bench-darkroom', target: 'bench', configuration: 'smoke' });

        expect({ regressed: refused(/regression/u)(regressed), ledgerRejected, updateRejected: refused(/floor-guard rejected loosened benchmark baseline/u)(updateRejected), baselineHeld, smoked }).toStrictEqual({
            regressed: true,
            ledgerRejected: true,
            updateRejected: true,
            baselineHeld: true,
            smoked: { success: true },
        });
    });
});
