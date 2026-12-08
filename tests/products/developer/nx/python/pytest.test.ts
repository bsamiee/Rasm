import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import python from '@rasm/nx-python';
import { Workspace } from '@rasm/testing/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [MODELS] --------------------------------------------------------------------------

const Commanded = Schema.Struct({ command: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pytest and benchmark targets', () => {
    test.for([
        { case: 'the test group installs the workspace package alone', dev: [], testing: ['helper'], source: uv.tested['proj/library/tests/test_library.py'] },
        {
            case: 'an earlier group installs the workspace package and the test group declares pytest directly',
            dev: ['helper'],
            testing: ['pytest>=8', 'typing-extensions'],
            source: 'from typing_extensions import TypeAliasType\n\ndef test_type_alias() -> None:\n    assert TypeAliasType("Item", int).__value__ is int\n',
        },
    ])('runs pytest with the selected group when $case', async ({ dev, testing, source }, { workspace }) => {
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
        uv.lock(workspace, { ...files, ...uv.application, ...uv.tested });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'test' });

        const edited = await workspace.write({ 'proj/application/pyproject.toml': uv.application['proj/application/pyproject.toml'].replace('["library"]', '["library", "packaging"]') }).graph(python);
        const after = await workspace.hashed({ graph: edited, project: 'library', target: 'test' });
        const result = await workspace.run({ graph: edited, project: 'library', target: 'test' });

        expect(after).not.toBe(before);
        expect(result.terminalOutput).toContain('lockfile');
        expect(result.success).toBe(false);
    });

    test.for(['.', 'nested'])('infers uncached bench under benchmarkPath, excludes hosted blender members from pytest targets, and separates tests from benchmarks with a uv root at %s', async (folder, { workspace }) => {
        const files = uv.workspace(['mypy'], [], ['pytest>=9']);
        uv.lock(
            workspace,
            {
                ...uv.library,
                ...uv.tested,
                [posix.join(folder, 'pyproject.toml')]: files['pyproject.toml'].replace('\n[tool.uv.workspace]', '\nbench = [{ include-group = "test" }, "pytest-benchmark==5.3.1"]\n\n[tool.uv.workspace]').replace('proj/*', posix.join(posix.relative(folder, '.'), 'proj/*')),
                'pytest.toml': '[pytest]\npython_files = ["*.py"]\n',
                'proj/library/tests/bench_library.py': 'from library import one\n\n\ndef test_bench(benchmark) -> None:\n    assert benchmark(one) == 1\n',
                'proj/hosted/pyproject.toml': '[project]\nname = "hosted"\nversion = "0.1.0"\n',
                'proj/hosted/blender_manifest.toml': 'id = "hosted"\nversion = "0.1.0"\n',
                'proj/hosted/case_blender.py': 'def test_blender() -> None:\n    assert True\n',
                'proj/hosted/bench_blender.py': 'def test_blender(benchmark: object) -> None:\n    assert benchmark is not None\n',
            },
            folder,
        );
        const graph = await workspace.graph(python, { outputPath: '.artifacts/uv/{projectName}', benchmarkPath: '.artifacts/pytest-benchmark/{projectName}' });
        const { command } = await Workspace.targetOptions(Commanded, { graph, project: 'library', target: 'bench' });
        const hostedTargets = graph.nodes['hosted']?.data.targets ?? {};

        const tested = await workspace.run({ graph, project: 'library', target: 'test' });
        vi.stubEnv('PYTEST_ADDOPTS', '--benchmark-disable');
        const bench = await workspace.run({ graph, project: 'library', target: 'bench' });

        expect({
            storageFlag: command.includes('--benchmark-autosave --benchmark-storage'),
            benchCache: graph.nodes['library']?.data.targets?.['bench']?.cache,
            hostedRoot: graph.nodes['hosted']?.data.root,
            hostedTargets: ['test' in hostedTargets, 'bench' in hostedTargets, 'check' in hostedTargets],
            testPassed: tested.success && tested.terminalOutput.includes('1 passed'),
            benchPassed: bench.success && bench.terminalOutput.includes('1 passed') && !bench.terminalOutput.includes('Saved benchmark data'),
            artifactsWritten: [existsSync(join(workspace.root, '.artifacts/pytest-benchmark/library')), existsSync(join(workspace.root, folder, '.benchmarks'))],
        }).toStrictEqual({
            storageFlag: true,
            benchCache: false,
            hostedRoot: 'proj/hosted',
            hostedTargets: [false, false, true],
            testPassed: true,
            benchPassed: true,
            artifactsWritten: [true, false],
        });
    });

    test('fails when a discovered test file collects zero cases', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace([], [], ['pytest>=8']), 'proj/library/tests/test_library.py': 'from library import one\n' });
        const graph = await workspace.graph(python);

        const result = await workspace.run({ graph, project: 'library', target: 'test' });

        expect(result.terminalOutput).toContain('collected 0 items');
        expect(result.success).toBe(false);
    });

    test.for([
        { case: 'an empty pytest.toml', beside: { 'proj/library/pytest.toml': '' }, tested: true },
        { case: 'an empty .pytest.toml', beside: { 'proj/library/.pytest.toml': '' }, tested: true },
        { case: 'no pytest file', beside: {}, tested: false },
    ])('infers test ($tested) for a member whose tests match only the pytest default patterns, below a uv root whose python_files match none, with $case in the member root', async ({ beside, tested }, { workspace }) => {
        const files = uv.workspace(['pytest>=8']);
        uv.lock(workspace, { ...files, ...uv.tested, ...beside, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.pytest.ini_options]\npython_files = ["check_*.py"]\n` });

        const graph = await workspace.graph(python);

        expect('test' in (graph.nodes['library']?.data.targets ?? {})).toBe(tested);
    });
});
