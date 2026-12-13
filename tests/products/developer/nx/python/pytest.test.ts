import { existsSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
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

    test('rejects a stale workspace lock before executing tests', async ({ workspace }) => {
        const files = uv.workspace([], [], ['pytest>=8']);
        const collected = 'pytest-collected';
        uv.lock(workspace, {
            ...files,
            ...uv.application,
            ...uv.tested,
            'proj/library/tests/conftest.py': `from pathlib import Path\n\nPath('${collected}').touch()\n`,
        });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'test' });
        const control = await workspace.run({ graph, project: 'library', target: 'test' });

        expect(control.success).toBe(true);
        expect(control.terminalOutput).toContain('1 passed');

        workspace.remove(collected);

        const edited = await workspace.write({ 'proj/application/pyproject.toml': uv.application['proj/application/pyproject.toml'].replace('["library"]', '["library", "packaging"]') }).graph(python);
        const after = await workspace.hashed({ graph: edited, project: 'library', target: 'test' });
        const result = await workspace.run({ graph: edited, project: 'library', target: 'test' });

        expect(after).not.toBe(before);
        expect(result.terminalOutput).toContain('lockfile');
        expect(result.success).toBe(false);
        expect(existsSync(join(workspace.root, collected))).toBe(false);
    });

    test.for(['.', 'nested'])('infers uncached bench under benchmarkPath, excludes hosted blender members from pytest targets, and separates tests from benchmarks with a uv root at %s', { timeout: 120_000 }, async (folder, { workspace }) => {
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
                'proj/hosted/blender_manifest.toml': 'id = "hosted"\nversion = "0.1.0"\n',
                'proj/hosted/case_blender.py': 'def test_blender() -> None:\n    assert True\n',
                'proj/hosted/bench_blender.py': 'def test_blender(benchmark: object) -> None:\n    assert benchmark is not None\n',
            },
            folder,
        );
        const graph = await workspace.graph(python, { outputPath: '.artifacts/uv/{projectName}', benchmarkPath: '.artifacts/pytest-benchmark/{projectName}', baselinesPath: 'tests/benchmarks/baselines' });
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
            benchCache: false,
            benchParallelism: false,
            benchConfigs: ['memory', 'smoke', 'update'],
            benchOutputDir: '.artifacts/pytest-benchmark/library',
            benchBaselinesDir: 'tests/benchmarks/baselines',
            retainsTimeoutConfig: true,
            benchTags: ['bench:headless', 'release'],
            hostedRoot: 'proj/hosted',
            hostedTargets: [false, false, true],
            testPassed: true,
            benchPassed: true,
            recordedBaseline: true,
            artifactsWritten: [true, false],
        });
    });

    test('skips bare pytest for suites depending on a distribution holding a Blender manifest and retains the test runner providing the host CLI', async ({ workspace }) => {
        uv.lock(workspace, {
            ...uv.workspace(['mypy'], [], ['pytest>=9']),
            'proj/host-suite/pyproject.toml': '[project]\nname = "host-suite"\nversion = "0.1.0"\ndependencies = ["host-harness"]\n\n[tool.uv.sources]\nhost-harness = { workspace = true }\n',
            'proj/host-suite/test_host.py': 'def test_host(): pass\n',
            'proj/host-harness/pyproject.toml': `[project]\nname = "host-harness"\nversion = "0.1.0"\n[project.scripts]\nrasm-blender-pytest = "host_harness:main"\n${uv.built}`,
            'proj/host-harness/src/host_harness/__init__.py': 'def main(): pass\n',
            'proj/host-harness/probe/blender_manifest.toml': 'id = "probe"\nversion = "0.1.0"\n',
            'proj/host-harness/test_support.py': 'def test_support(): pass\n',
            ...uv.tested,
        });
        const graph = await workspace.graph(python);

        expect(graph.nodes['host-suite']?.data.targets).toHaveProperty('check');
        expect(graph.nodes['host-suite']?.data.targets).not.toHaveProperty('test');
        expect(graph.nodes['host-harness']?.data.targets).toHaveProperty('test');
        expect(graph.nodes['library']?.data.targets).toHaveProperty('test');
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
