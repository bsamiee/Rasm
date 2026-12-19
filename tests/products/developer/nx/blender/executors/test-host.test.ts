import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import blender from '@rasm/nx-blender';
import { testHost } from '@rasm/nx-blender/executors/test-host/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const, arch: 'arm64' as const }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE = 'apps/marker/marker_tools-1.2.3.zip';
const SUPPORT = 'tests/support/python/blender_host';
const SCRIPT = 'rasm-blender-pytest';
const CASE = 'tests/apps/marker/bench_render.py::test_render';
const PASSED = '<testsuites><testsuite name="pytest" tests="2" skipped="0" failures="0" errors="0"/></testsuites>';

// --- [MODELS] --------------------------------------------------------------------------

const decodeArguments = Schema.decodeSync(Schema.fromJsonString(Schema.Array(Schema.String)));
const decodeComparison = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Suite })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, extra = '') => `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "${version}"\n${extra}`;
const pyproject = (name: string) => `[project]\nname = "${name}"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n`;

const completed = (pCoreRatio = 0.99) => ({ 'session/session-exit.json': Formatter.formatJson({ exit_code: 0, duration_seconds: 5, ru_maxrss_bytes: 900_000_000, blender_version: '5.4.0', blender_build_hash: 'e7f0c6a48a81', instructions: 500_000, pcore_ratio: pCoreRatio }), 'session/pytest.xml': PASSED });

const measured = (pCoreRatio: number) => ({
    ...completed(pCoreRatio),
    'session/metrics.json': Formatter.formatJson({ render: { [CASE]: [{ render_ns: 420_000_000, render_sample_ns: 10_000_000, render_peak_bytes: 134_742_016 }] } }),
    'session/benchmark.json': Formatter.formatJson({ benchmarks: [{ name: 'test_render', fullname: CASE, stats: { data: globalThis.Array.from({ length: 15 }, (_, index) => 0.01 + index * 0.0001) } }] }),
});

const test = Workspace.it.extend('suites', async ({ workspace }) => {
    workspace
        .install(import.meta.resolve('@rasm/nx-blender/package.json'))
        .write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n.cache\nreceived.json\n',
            'environment/pyproject.toml': `[tool.uv.workspace]\nmembers = ["../apps/*", "../${SUPPORT}", "../tests/apps/*"]\n`,
            'apps/marker/blender_manifest.toml': manifest('1.2.3'),
            'apps/marker/pyproject.toml': pyproject('marker-tools'),
            [`${SUPPORT}/pyproject.toml`]: `${pyproject('rasm-blender-host')}\n[project.scripts]\n${SCRIPT} = "rasm.blender_host.runner:main"\n`,
            'tests/apps/marker/pyproject.toml': pyproject('marker-suite'),
            'tests/apps/marker/test_panel.py': 'def test_panel():\n    pass\n',
            'tests/apps/marker/bench_render.py': 'def test_render(benchmark):\n    pass\n',
        });
    execFileSync(...workspace.spawned('uv', ['lock', '--offline', '--quiet'], { cwd: join(workspace.root, 'environment') }));
    await workspace.zip(ARCHIVE, { 'blender_manifest.toml': manifest('1.2.3') });
    const graph = await workspace.graph(blender, { testSupport: SUPPORT, artifactsPath: '.artifacts/blender', suites: { 'tests/apps/marker': { manifest: 'apps/marker/blender_manifest.toml', ui: true } } });
    workspace.commands({
        uv: `case "$4" in
    --no-project) PATH="\${PATH#*:}" exec uv "$@" ;;
esac
exec node --input-type=module -e '
    import { copyFileSync, existsSync, writeFileSync } from "node:fs";
    import { join } from "node:path";
    import { parseArgs } from "node:util";
    const words = process.argv.slice(1);
    const split = words.indexOf("--");
    const { values: { artifacts } } = parseArgs({ args: words.slice(0, split), options: { artifacts: { type: "string" } }, strict: false });
    const { values } = parseArgs({ args: words.slice(split + 1), options: { junitxml: { type: "string" }, "benchmark-json": { type: "string" } }, strict: false });
    const paths = { "session-exit.json": join(artifacts, "session-exit.json"), "metrics.json": join(artifacts, "metrics.json"), "pytest.xml": values.junitxml, "benchmark.json": values["benchmark-json"] };
    writeFileSync("received.json", JSON.stringify(words));
    Object.entries(paths).filter(([file, destination]) => destination !== undefined && existsSync(join("session", file))).forEach(([file, destination]) => copyFileSync(join("session", file), destination));
' -- "$@"`,
    });
    return {
        run: (target: string, configuration?: string, overrides?: object) => workspace.execute(testHost, { graph, project: 'marker-suite', target, configuration }, overrides),
        received: () => {
            const words = decodeArguments(readFileSync(join(workspace.root, 'received.json'), 'utf-8'));
            const separator = words.indexOf('--');
            const script = words.indexOf(SCRIPT);
            const session = words.slice(script + 1, separator);
            return { uv: words.slice(0, script + 1), option: (name: string) => session[session.indexOf(name) + 1], session, pytest: words.slice(separator + 1) };
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('session', () => {
    test('opens the packed archive in the chosen Blender and hands forwarded words to pytest alone', async ({ workspace, suites }) => {
        workspace.write(completed());

        await suites.run('test-host', undefined, { blenderBin: '/opt/blender/blender', gpuBackend: 'auto', timeout: 600, __unparsed__: ['-k', 'panel'] });

        const { uv, option, session, pytest } = suites.received();

        expect(uv).toStrictEqual(['run', '--locked', '--no-active', '--isolated', '--project', join(workspace.root, 'environment'), '--package', 'marker-suite', '--no-default-groups', '--group', 'test', SCRIPT]);
        expect(Record.fromIterableWith(['--archive', '--blender-bin', '--gpu-backend', '--mode', '--timeout'], (name) => [name, option(name)])).toStrictEqual({ '--archive': join(workspace.root, ARCHIVE), '--blender-bin': '/opt/blender/blender', '--gpu-backend': 'metal', '--mode': 'headless', '--timeout': '600' });
        expect(session).not.toContain('-k');
        expect([pytest[0], pytest.slice(-2)]).toStrictEqual([join(workspace.root, 'tests/apps/marker'), ['-k', 'panel']]);
    });

    test('opens a window for the ui configuration and reads a report whose root is one testsuite', async ({ workspace, suites }) => {
        workspace.write({ ...completed(), 'session/pytest.xml': '<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="test_panel"/></testsuite>' });

        await expect(suites.run('test-host', 'ui')).resolves.toStrictEqual({ success: true });
        expect(suites.received().option('--mode')).toBe('ui');
    });

    test('collects benchmark files under a marker the caller forwards in the viewport', async ({ workspace, suites }) => {
        workspace.write(completed());

        await suites.run('bench', 'viewport', { smoke: true, __unparsed__: ['-m', 'blender_ui'] });

        const { option, pytest } = suites.received();

        expect([option('--mode'), pytest[pytest.indexOf('-o') + 1], pytest.slice(-2)]).toStrictEqual(['viewport', 'python_files=bench_*.py', ['-m', 'blender_ui']]);
    });
});

describe('archive', () => {
    test('is refused as missing beside an earlier version and an unfinished file', async ({ workspace, suites }) => {
        workspace.write({ [ARCHIVE]: null, 'apps/marker/.marker_tools-1.2.3.zip': 'unfinished' });
        await workspace.zip('apps/marker/marker_tools-1.2.2.zip', { 'blender_manifest.toml': manifest('1.2.2') });

        await expect(suites.run('test-host')).rejects.toThrow('marker-suite:test-host: missing (built platform archive)');
        expect(existsSync(join(workspace.root, 'received.json'))).toBe(false);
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
        { case: 'no session verdict', files: { 'session/session-exit.json': null }, refusal: /^marker-suite:test-host: missing \(.*session-exit\.json\)$/v },
        { case: 'no pytest report', files: { 'session/pytest.xml': null }, refusal: /^marker-suite:test-host: missing \(.*pytest\.xml\)$/v },
        { case: 'a report cut short', files: { 'session/pytest.xml': '<testsuites><testsuite tests="2"' }, refusal: /pytest\.xml: undecodable/v },
        { case: 'a skipped test', files: { 'session/pytest.xml': PASSED.replace('skipped="0"', 'skipped="1"') }, refusal: /refused \(tests=2 skipped=1 failures=0 errors=0\)$/v },
        { case: 'a failed test', files: { 'session/pytest.xml': PASSED.replace('failures="0"', 'failures="1"') }, refusal: /refused \(tests=2 skipped=0 failures=1 errors=0\)$/v },
        { case: 'a setup error', files: { 'session/pytest.xml': PASSED.replace('errors="0"', 'errors="1"') }, refusal: /refused \(tests=2 skipped=0 failures=0 errors=1\)$/v },
        { case: 'no test run', files: { 'session/pytest.xml': PASSED.replace('tests="2"', 'tests="0"') }, refusal: /refused \(tests=0 skipped=0 failures=0 errors=0\)$/v },
    ])('fails a session that exits 0 with $case', async ({ files, refusal }, { workspace, suites }) => {
        workspace.write(completed()).write(files);

        await expect(suites.run('test-host')).rejects.toThrow(refusal);
    });
});

describe('benchmark', () => {
    test('runs each smoke case with sampling disabled and no merge base', async ({ workspace, suites }) => {
        workspace.write(completed());

        await expect(suites.run('bench', 'smoke')).resolves.toStrictEqual({ success: true });

        expect(suites.received().pytest).toContain('--benchmark-disable');
        expect(suites.received().pytest).not.toContain('--benchmark-json');
        expect(existsSync(join(workspace.root, '.artifacts/blender/marker-suite/bench/suite.json'))).toBe(false);
    });

    test('fails a measured round with less than 98% of its time on performance cores', async ({ workspace, suites, onTestFinished }) => {
        const restore = vi.spyOn(NxWorkspace, 'restore').mockReturnValue(() => Effect.void);
        onTestFinished(() => restore.mockRestore());
        workspace.write(measured(0.979)).committed();

        await expect(suites.run('bench', undefined, { base: 'HEAD' })).rejects.toSatisfy(matchError(/P-core residency below 98%/v));
    });

    test('compares measured rounds with exactly 98% of their time on performance cores', async ({ workspace, suites, onTestFinished }) => {
        const restore = vi.spyOn(NxWorkspace, 'restore').mockReturnValue(() => Effect.void);
        onTestFinished(() => restore.mockRestore());
        workspace.write(measured(0.98)).committed();

        await expect(suites.run('bench', undefined, { base: 'HEAD' })).resolves.toStrictEqual({ success: true });

        const { head, base } = decodeComparison(readFileSync(join(workspace.root, '.artifacts/blender/marker-suite/bench/suite.json'), 'utf-8'));

        expect(head.host?.pCoreRatio).toBe(0.98);
        expect(base.benchmarks.find(({ name }) => name === CASE)?.metrics['render_peak_bytes']?.samples).toContain(134_742_016);
        expect(suites.received().pytest).toContain('--benchmark-min-rounds=10');
    });
});
