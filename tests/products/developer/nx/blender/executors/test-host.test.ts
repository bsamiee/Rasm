import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import blender from '@rasm/nx-blender';
import { testHost } from '@rasm/nx-blender/executors/test-host/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const, arch: 'arm64' as const }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE = 'apps/marker/marker_tools-1.2.3.zip';
const VERDICT = { blender_version: '5.4.0', blender_build_hash: '51d3ae372f', instructions: 500_000, pcore_ratio: 0.99 };
const PASSED = '<testsuites><testsuite name="pytest" tests="2" skipped="0" failures="0" errors="0"/></testsuites>';
const SESSION = [
    `printf '%s\\n' "$@" > received.txt`,
    'while [ $# -gt 0 ]; do case "$1" in --artifacts) artifacts="$2" ;; --junitxml) report="$2" ;; --benchmark-json) benchmark="$2" ;; esac; shift; done',
    'if [ -f session/verdict.json ]; then cp session/verdict.json "$artifacts/session-exit.json"; fi',
    'if [ -f session/metrics.json ]; then cp session/metrics.json "$artifacts/metrics.json"; fi',
    'if [ -f session/pytest.xml ]; then cp session/pytest.xml "$report"; fi',
    'if [ -n "$benchmark" ] && [ -f session/benchmark.json ]; then cp session/benchmark.json "$benchmark"; fi',
].join('\n');

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, extra = '') => `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "${version}"\n${extra}`;
const pyproject = (name: string) => `[project]\nname = "${name}"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n`;

const measured = ({ pCoreRatio = VERDICT.pcore_ratio, seconds = 0.01, peakBytes = 134_742_016 } = {}) => ({
    'session/verdict.json': Formatter.formatJson({ ...VERDICT, pcore_ratio: pCoreRatio }),
    'session/metrics.json': Formatter.formatJson({ render: { test_render: [{ render_ns: 420_000_000, render_sample_ns: 10_000_000, render_peak_bytes: peakBytes }] } }),
    'session/pytest.xml': PASSED,
    'session/benchmark.json': Formatter.formatJson({ benchmarks: [{ name: 'test_render', stats: { data: globalThis.Array.from({ length: 15 }, (_, index) => seconds + index * 0.0001) } }] }),
});

const test = Workspace.it.extend('suites', async ({ workspace }) => {
    workspace
        .install(import.meta.resolve('@rasm/nx-blender/package.json'))
        .write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\nsession\nreceived.txt\n*.zip\n',
            'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*", "../support/session", "../tests/apps/*"]\n',
            'apps/marker/blender_manifest.toml': manifest('1.2.3'),
            'apps/marker/pyproject.toml': pyproject('marker-tools'),
            'support/session/project.json': '{ "name": "blender-session" }',
            'support/session/pyproject.toml': `${pyproject('blender-session')}\n[project.scripts]\nblender-pytest = "blender_session:main"\n`,
            'tests/apps/marker/pyproject.toml': pyproject('marker-suite'),
            'tests/apps/marker/test_panel.py': 'def test_panel():\n    pass\n',
            'tests/apps/marker/bench_render.py': 'def test_render(benchmark):\n    pass\n',
        });
    execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'environment') }));
    await workspace.zip(ARCHIVE, { 'blender_manifest.toml': manifest('1.2.3') });
    const graph = await workspace.graph(blender, { testSupport: 'support/session', artifactsPath: '.artifacts/blender', suites: { 'tests/apps/marker': { manifest: 'apps/marker/blender_manifest.toml', ui: true } } });
    workspace.commands({ uv: SESSION });
    return {
        run: (target: string, configuration?: string, overrides?: object) => workspace.execute(testHost, { graph, project: 'marker-suite', target, configuration }, overrides),
        received: () => {
            const words = readFileSync(join(workspace.root, 'received.txt'), 'utf-8').trim().split('\n');
            const separator = words.indexOf('--');
            const session = words.slice(words.indexOf('blender-pytest') + 1, separator);
            return { option: (name: string) => session[session.indexOf(name) + 1], session, pytest: words.slice(separator + 1) };
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('session', () => {
    test('opens the packed archive in the chosen Blender and hands forwarded words to pytest alone', async ({ workspace, suites }) => {
        workspace.write(measured());

        await suites.run('test-host', undefined, { blenderBin: '/opt/blender/blender', gpuBackend: 'auto', timeout: 600, __unparsed__: ['-k', 'panel'] });

        const { option, session, pytest } = suites.received();

        expect(Record.fromIterableWith(['--archive', '--blender-bin', '--gpu-backend', '--mode', '--timeout'], (name) => [name, option(name)])).toStrictEqual({ '--archive': join(workspace.root, ARCHIVE), '--blender-bin': '/opt/blender/blender', '--gpu-backend': 'metal', '--mode': 'headless', '--timeout': '600' });
        expect(session).not.toContain('-k');
        expect([pytest[0], pytest.slice(-2)]).toStrictEqual([join(workspace.root, 'tests/apps/marker'), ['-k', 'panel']]);
    });

    test('opens a window for the ui configuration and reads a report whose root is one testsuite', async ({ workspace, suites }) => {
        workspace.write({ ...measured(), 'session/pytest.xml': '<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="test_panel"/></testsuite>' });

        await expect(suites.run('test-host', 'ui')).resolves.toStrictEqual({ success: true });
        expect(suites.received().option('--mode')).toBe('ui');
    });

    test('collects benchmark files under a marker the caller forwards in the viewport', async ({ workspace, suites }) => {
        workspace.write(measured());

        await suites.run('bench', 'viewport', { smoke: true, __unparsed__: ['-m', 'blender_ui'] });

        const { option, pytest } = suites.received();

        expect([option('--mode'), pytest[pytest.indexOf('-o') + 1], pytest.slice(-2)]).toStrictEqual(['viewport', 'python_files=bench_*.py', ['-m', 'blender_ui']]);
    });
});

describe('archive', () => {
    test('is refused as missing beside an earlier version and an unfinished file', async ({ workspace, suites }) => {
        workspace.write({ ...measured(), [ARCHIVE]: null, 'apps/marker/.marker_tools-1.2.3.zip': 'unfinished' });
        await workspace.zip('apps/marker/marker_tools-1.2.2.zip', { 'blender_manifest.toml': manifest('1.2.2') });

        await expect(suites.run('test-host')).rejects.toThrow('marker-suite:test-host: missing (built platform archive)');
        expect(existsSync(join(workspace.root, 'received.txt'))).toBe(false);
    });

    test('is refused as ambiguous when two load on the machine, naming both', async ({ workspace, suites }) => {
        const second = 'apps/marker/marker_tools-1.2.3-macos_arm64.zip';
        await workspace.zip(second, { 'blender_manifest.toml': manifest('1.2.3', 'platforms = ["macos-arm64"]\n') });

        const run = suites.run('test-host');

        await expect(run).rejects.toThrow(/^marker-suite:test-host: ambiguous/v);

        await Promise.all([ARCHIVE, second].map((archive) => expect(run).rejects.toThrow(join(workspace.root, archive))));
    });
});

describe('verdict', () => {
    test.for([
        { case: 'no session verdict', files: { 'session/verdict.json': null }, refusal: /^marker-suite:test-host: missing \(.*session-exit\.json\)$/v },
        { case: 'no pytest report', files: { 'session/pytest.xml': null }, refusal: /^marker-suite:test-host: missing \(.*pytest\.xml\)$/v },
        { case: 'a report cut short', files: { 'session/pytest.xml': '<testsuites><testsuite tests="2"' }, refusal: /pytest\.xml: undecodable/v },
        { case: 'a skipped test', files: { 'session/pytest.xml': PASSED.replace('skipped="0"', 'skipped="1"') }, refusal: /refused \(tests=2 skipped=1 failures=0 errors=0\)$/v },
        { case: 'a failed test', files: { 'session/pytest.xml': PASSED.replace('failures="0"', 'failures="1"') }, refusal: /refused \(tests=2 skipped=0 failures=1 errors=0\)$/v },
        { case: 'a setup error', files: { 'session/pytest.xml': PASSED.replace('errors="0"', 'errors="1"') }, refusal: /refused \(tests=2 skipped=0 failures=0 errors=1\)$/v },
        { case: 'no test run', files: { 'session/pytest.xml': PASSED.replace('tests="2"', 'tests="0"') }, refusal: /refused \(tests=0 skipped=0 failures=0 errors=0\)$/v },
    ])('fails a session that exits 0 with $case', async ({ files, refusal }, { workspace, suites }) => {
        workspace.write(measured()).write(files);

        await expect(suites.run('test-host')).rejects.toThrow(refusal);
    });
});

describe('benchmark gate', () => {
    const baseline = Suite.resolvePath({ directory: 'tests/benchmarks/baselines', ecosystem: 'blender', suite: 'marker-suite', platform: 'darwin', arch: 'arm64', gpu: 'metal', cpuCores: availableParallelism(), toolchain: `${VERDICT.blender_version}-${VERDICT.blender_build_hash}` });

    test.beforeEach(async ({ workspace, suites }) => {
        workspace.write(measured());
        await suites.run('bench', 'gpu', { updateBaseline: true });
        workspace.committed();
    });

    test('keeps one baseline per Blender build and GPU, which slower renders on the same counts pass', async ({ workspace, suites }) => {
        expect(existsSync(join(workspace.root, baseline))).toBe(true);

        workspace.write(measured({ seconds: 0.03 }));

        await expect(suites.run('bench', 'gpu')).resolves.toStrictEqual({ success: true });
    });

    test.for([
        { case: 'twice the render memory', change: { peakBytes: 2 * 134_742_016 }, refusal: /render_peak_bytes.*median-regression/v },
        { case: 'less than 98% of its time on performance cores', change: { pCoreRatio: 0.979 }, refusal: /P-core residency below 98%/v },
    ])('fails a run with $case', async ({ change, refusal }, { workspace, suites }) => {
        workspace.write(measured(change));

        await expect(suites.run('bench', 'gpu')).rejects.toSatisfy(matchError(refusal));
    });

    test('takes a run with exactly 98% of its time on performance cores', async ({ workspace, suites }) => {
        workspace.write(measured({ pCoreRatio: 0.98 }));

        await expect(suites.run('bench', 'gpu')).resolves.toStrictEqual({ success: true });
    });

    test('is skipped by a smoke run, which measures nothing', async ({ workspace, suites }) => {
        workspace.write({ ...measured(), 'session/benchmark.json': null, 'session/metrics.json': null });

        await expect(suites.run('bench', 'smoke')).resolves.toStrictEqual({ success: true });
        expect(suites.received().pytest).toContain('--benchmark-disable');
    });
});
