import { existsSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pytest and benchmark targets', () => {
    test('updates the test target when the first test is added and the last is removed', async ({ workspace }) => {
        const file = 'proj/library/tests/test_library.py';
        uv.lock(workspace, uv.workspace([], [], ['pytest>=8']));
        const empty = await workspace.graph(python);

        expect(empty.nodes['library']?.data.targets).not.toHaveProperty('test');

        const populated = await workspace.write({ [file]: uv.tested[file] }).graph(python);
        const result = await workspace.run({ graph: populated, project: 'library', target: 'test' });

        expect(result.success).toBe(true);
        expect(result.terminalOutput).toContain('1 passed');

        const removed = await workspace.remove(file).graph(python);

        expect(removed.nodes['library']?.data.targets).not.toHaveProperty('test');
    });

    test.for([
        { case: 'test group installs workspace package only', dev: [], testing: ['helper'], source: uv.tested['proj/library/tests/test_library.py'] },
        {
            case: 'earlier group installs workspace package and test group declares pytest directly',
            dev: ['helper'],
            testing: ['pytest>=8', 'typing-extensions'],
            source: 'from typing_extensions import TypeAliasType\n\ndef test_type_alias() -> None:\n    assert TypeAliasType("Item", int).__value__ is int\n',
        },
    ])('runs pytest with selected group when $case', async ({ dev, testing, source }, { workspace }) => {
        uv.lock(workspace, {
            ...uv.workspace(dev, ['helper'], testing),
            'proj/library/tests/test_library.py': source,
            'proj/helper/pyproject.toml': `[project]\nname = "helper"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["pytest>=8"]\n`,
        });
        const graph = await workspace.graph(python);

        const result = await workspace.run({ graph, project: 'library', target: 'test' });

        expect(result.success).toBe(true);
    });

    test('keeps member tests frozen against unrelated sibling manifest and markdown edits while root check--python catches stale locks', async ({ workspace }) => {
        uv.lock(workspace, {
            ...uv.workspace([], [], ['pytest>=8']),
            ...uv.application,
            ...uv.tested,
            'proj/library/README.md': '# library\n',
        });
        const graph = await workspace.graph(python);
        const beforeTest = await workspace.hashed({ graph, project: 'library', target: 'test' });
        const beforeCheck = await workspace.hashed({ graph, project: 'uv-tutorial', target: 'check--python' });

        const afterReadme = await workspace.hashed({ graph: await workspace.write({ 'proj/library/README.md': '# updated\n' }).graph(python), project: 'library', target: 'test' });
        const edited = await workspace.write({ 'proj/application/pyproject.toml': uv.application['proj/application/pyproject.toml'].replace('["library"]', '["library", "packaging"]') }).graph(python);
        const afterSiblingTest = await workspace.hashed({ graph: edited, project: 'library', target: 'test' });
        const afterSiblingCheck = await workspace.hashed({ graph: edited, project: 'uv-tutorial', target: 'check--python' });
        const tested = await workspace.run({ graph: edited, project: 'library', target: 'test' });
        const rootChecked = await workspace
            .execute(runCommands, { graph: edited, project: 'uv-tutorial', target: 'check--python' })
            .then(() => true)
            .catch(() => false);

        expect({
            readmeIgnored: afterReadme === beforeTest,
            siblingIgnored: afterSiblingTest === beforeTest,
            testPassed: tested.success && tested.terminalOutput.includes('1 passed'),
            rootCheckInvalidated: afterSiblingCheck !== beforeCheck,
            rootCheckRejectedStaleLock: !rootChecked,
        }).toStrictEqual({
            readmeIgnored: true,
            siblingIgnored: true,
            testPassed: true,
            rootCheckInvalidated: true,
            rootCheckRejectedStaleLock: true,
        });
    });

    test.for(['.', 'nested'])('infers uncached bench under benchmarkPath, excludes hostedManifests members from pytest targets, and separates tests from benchmarks with a uv root at %s', { timeout: 120_000 }, async (folder, { workspace }) => {
        const files = uv.workspace(['mypy'], [], ['pytest>=9', 'pytest-timeout']);
        uv.lock(
            workspace,
            {
                ...uv.library,
                ...uv.tested,
                [posix.join(folder, 'pyproject.toml')]:
                    `${files['pyproject.toml'].replace('\n[tool.uv.workspace]', `\nbench = [{ include-group = "test" }, "pytest-benchmark==5.3.1", "pytest-memray==1.11.0; sys_platform != 'win32'", "bench-support"]\n\n[tool.uv.workspace]`).replace('proj/*', posix.join(posix.relative(folder, '.'), 'proj/*'))}bench-support = { workspace = true }\n`,
                'proj/bench-support/pyproject.toml': `[project]\nname = "bench-support"\nversion = "0.1.0"\n[project.entry-points.pytest11]\nbench_support = "bench_support"\n${uv.built}`,
                'proj/bench-support/src/bench_support/__init__.py': 'import pytest\n\n@pytest.fixture\ndef bench_probe():\n    return 17\n',
                'pytest.toml': '[pytest]\npython_files = ["*.py"]\nstrict = true\ntimeout = "30"\n',
                'proj/library/tests/bench_library.py': `import tracemalloc

from library import one


def test_bench(benchmark, bench_probe) -> None:
    size = one() + bench_probe
    assert benchmark(bytes, size) == bytes(18)
    tracemalloc.start()
    try:
        result = bytes(size)
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    assert len(result) == size
    benchmark.extra_info["peak_bytes"] = peak
`,
                'proj/hosted/pyproject.toml': '[project]\nname = "hosted"\nversion = "0.1.0"\n',
                'proj/hosted/host_manifest.toml': 'id = "hosted"\nversion = "0.1.0"\n',
                'proj/hosted/case_host.py': 'def test_host() -> None:\n    assert True\n',
                'proj/hosted/bench_host.py': 'def test_host(benchmark: object) -> None:\n    assert benchmark is not None\n',
            },
            folder,
        );
        const graph = await workspace.graph(python, { outputPath: '.artifacts/uv/{projectName}', benchmarkPath: '.artifacts/pytest-benchmark/{projectName}', baselinesPath: 'tests/benchmarks/baselines', hostedManifests: ['host_manifest.toml'] });
        const benchTarget = graph.nodes['library']?.data.targets?.['bench'];
        const benchOptions = await Workspace.targetOptions(bench.options, { graph, project: 'library', target: 'bench' });
        const hostedTargets = graph.nodes['hosted']?.data.targets ?? {};

        const tested = await workspace.run({ graph, project: 'library', target: 'test' });
        const smoked = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'smoke' });
        const timed = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'update' });
        const { ecosystem, suite, host } = Schema.decodeSync(Suite.Json)(readFileSync(join(workspace.root, benchOptions.outputDir, 'library.suite.json'), 'utf-8'));

        expect({
            benchExecutor: benchTarget?.executor,
            benchCache: benchTarget?.cache,
            benchParallelism: benchTarget?.parallelism,
            benchConfigs: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
            benchOutputDir: benchOptions.outputDir,
            benchBaselinesDir: benchOptions.baselinesDir,
            retainsTimeoutConfig: benchOptions.timeoutPlugin,
            benchTags: graph.nodes['library']?.data.tags,
            hostedRoot: graph.nodes['hosted']?.data.root,
            hostedTargets: ['test' in hostedTargets, 'bench' in hostedTargets, 'check' in hostedTargets],
            testPassed: tested.success && tested.terminalOutput.includes('1 passed'),
            benchPassed: smoked.success && timed.success,
            recordedBaseline: existsSync(Suite.resolvePath({ directory: join(workspace.root, 'tests/benchmarks/baselines'), ecosystem, suite, ...host })),
            artifactsWritten: [existsSync(join(workspace.root, '.artifacts/pytest-benchmark/library')), existsSync(join(workspace.root, folder, '.benchmarks'))],
        }).toStrictEqual({
            benchExecutor: '@rasm/nx-python:bench',
            benchCache: undefined,
            benchParallelism: false,
            benchConfigs: ['memory', 'paired', 'smoke', 'update', 'update-force'],
            benchOutputDir: '.artifacts/pytest-benchmark/library',
            benchBaselinesDir: 'tests/benchmarks/baselines',
            retainsTimeoutConfig: true,
            benchTags: ['release'],
            hostedRoot: 'proj/hosted',
            hostedTargets: [false, false, true],
            testPassed: true,
            benchPassed: true,
            recordedBaseline: true,
            artifactsWritten: [true, false],
        });
    });

    test('skips bare pytest for suites depending on a distribution holding a configured hostedManifest and infers them when unconfigured', async ({ workspace }) => {
        uv.lock(workspace, {
            ...uv.workspace(['mypy'], [], ['pytest>=9']),
            'proj/host-suite/pyproject.toml': '[project]\nname = "host-suite"\nversion = "0.1.0"\ndependencies = ["host-harness"]\n\n[tool.uv.sources]\nhost-harness = { workspace = true }\n',
            'proj/host-suite/test_host.py': 'def test_host(): pass\n',
            'proj/host-harness/pyproject.toml': `[project]\nname = "host-harness"\nversion = "0.1.0"\n[project.scripts]\nhost-pytest = "host_harness:main"\n${uv.built}`,
            'proj/host-harness/src/host_harness/__init__.py': 'def main(): pass\n',
            'proj/host-harness/probe/host_manifest.toml': 'id = "probe"\nversion = "0.1.0"\n',
            'proj/host-harness/test_support.py': 'def test_support(): pass\n',
            ...uv.tested,
        });
        const configured = await workspace.graph(python, { hostedManifests: ['host_manifest.toml'] });
        const unconfigured = await workspace.graph(python);

        expect(configured.nodes['host-suite']?.data.targets).toHaveProperty('check');
        expect(configured.nodes['host-suite']?.data.targets).not.toHaveProperty('test');
        expect(configured.nodes['host-harness']?.data.targets).toHaveProperty('test');
        expect(configured.nodes['library']?.data.targets).toHaveProperty('test');
        expect(unconfigured.nodes['host-suite']?.data.targets).toHaveProperty('test');
    });

    test('fails when a discovered test file collects zero cases', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace([], [], ['pytest>=8']), 'proj/library/tests/test_library.py': 'from library import one\n' });
        const graph = await workspace.graph(python);

        const result = await workspace.run({ graph, project: 'library', target: 'test' });

        expect(result.terminalOutput).toContain('collected 0 items');
        expect(result.success).toBe(false);
    });

    test.for([
        { case: 'empty pytest.toml', beside: { 'proj/library/pytest.toml': '' }, tested: true },
        { case: 'no pytest file', beside: {}, tested: false },
    ])('infers test ($tested) for member whose tests match only pytest default patterns, below uv root whose python_files match none, with $case in member root', async ({ beside, tested }, { workspace }) => {
        const files = uv.workspace(['pytest>=8']);
        uv.lock(workspace, { ...files, ...uv.tested, ...beside, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.pytest.ini_options]\npython_files = ["check_*.py"]\n` });

        const graph = await workspace.graph(python);

        expect('test' in (graph.nodes['library']?.data.targets ?? {})).toBe(tested);
    });
});
