import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { Pytest } from '@rasm/nx/benchmark/pytest';
import { Suite } from '@rasm/nx/benchmark/suite';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pytestBenchmarkJson = ({ seconds = 0.001, peakBytes = 4096, extraLeaks = 0 }: { readonly seconds?: number; readonly peakBytes?: number; readonly extraLeaks?: number } = {}) =>
    Formatter.formatJson({
        benchmarks: [
            {
                name: 'test_kernel',
                fullname: 'suites/bench_core.py::test_kernel',
                stats: { data: Array.makeBy(12, (index) => seconds + (index % 3) * 1e-6) },
                extra_info: { digest: 'sha256:abc', peak_bytes: peakBytes, leaked_objects: extraLeaks },
            },
        ],
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pytest-benchmark decoder', () => {
    test('converts raw sample seconds to nanoseconds and decodes extra_info metrics and digest', async () => {
        const suite = await Effect.runPromise(Pytest.decode(pytestBenchmarkJson({ seconds: 0.002 }), 'core', 'out.json'));

        expect({
            ecosystem: suite.ecosystem,
            name: suite.benchmarks[0]?.name,
            digest: suite.benchmarks[0]?.digest,
            wallUnit: suite.benchmarks[0]?.metrics['wall_ns']?.unit,
            wallFirst: suite.benchmarks[0]?.metrics['wall_ns']?.samples[0],
            leakBudget: suite.benchmarks[0]?.metrics['leaked_objects']?.budget,
        }).toStrictEqual({
            ecosystem: 'python',
            name: 'suites/bench_core.py::test_kernel',
            digest: 'sha256:abc',
            wallUnit: 'ns',
            wallFirst: 2_000_000,
            leakBudget: 'zero-tolerance',
        });
    });
});

describe('@rasm/nx-python:bench executor', () => {
    test('runs smoke and memory checks, requires a committed count baseline for gated runs, and refuses regressions and partial updates', { timeout: 120_000 }, async ({ workspace }) => {
        const files = uv.workspace([], [], ['pytest>=9']);
        uv.lock(workspace, {
            ...Record.mapKeys({ ...uv.library, ...uv.tested }, (file) => file.replace('proj/', 'tests/benchmarks/python/')),
            'pyproject.toml': files['pyproject.toml'].replace('proj/*', 'tests/benchmarks/python/*').replace('\n[tool.uv.workspace]', '\nbench = [{ include-group = "test" }, "pytest-benchmark==5.3.1"]\n\n[tool.uv.workspace]'),
            'tests/benchmarks/python/library/bench_core.py': 'def test_kernel(benchmark) -> None:\n    assert benchmark(lambda: 1 + 1) == 2\n',
            'tests/benchmarks/python/library/bench_memory.py': 'import pytest\n\n@pytest.mark.limit_memory("10 MB")\ndef test_mem() -> None:\n    assert True\n',
        });
        const graph = await workspace.graph(python, { benchmarkPath: '.artifacts/pytest-benchmark/{projectName}' });
        const benchOptions = await Workspace.targetOptions(bench.options, { graph, project: 'library', target: 'bench' });

        const argsLog = join(workspace.root, 'uv-args.log');
        const envLog = join(workspace.root, 'uv-env.log');
        const stubUv = [
            `printf '%s\\n' "$*" >> "${argsLog}"`,
            `printf '%s|%s|%s|%s|%s\\n' "$VECLIB_MAXIMUM_THREADS" "$OMP_NUM_THREADS" "$OPENBLAS_NUM_THREADS" "$OIIO_THREADS" "$PYTHONHASHSEED" > "${envLog}"`,
            'out=""',
            'while [ $# -gt 0 ]; do case "$1" in --benchmark-json) out="$2"; shift 2 ;; *) shift ;; esac; done',
            'if [ -n "$out" ]; then mkdir -p "$(dirname "$out")" && cp "$FIXTURE_PYTEST_JSON" "$out"; fi',
        ].join('\n');
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: stubUv });

        const baseFile = join(workspace.root, 'base.json');
        const slowFile = join(workspace.root, 'slow.json');
        const leakFile = join(workspace.root, 'leak.json');
        workspace.write({
            'base.json': pytestBenchmarkJson({ seconds: 0.001, extraLeaks: 0 }),
            'slow.json': pytestBenchmarkJson({ peakBytes: 8192 }),
            'leak.json': pytestBenchmarkJson({ seconds: 0.001, extraLeaks: 1 }),
        });

        const baselinePath = Suite.resolvePath({ directory: join(workspace.root, 'tests/benchmarks/baselines'), ecosystem: 'python', suite: 'library', platform, arch, cpuCores: availableParallelism() });

        vi.stubEnv('FIXTURE_PYTEST_JSON', baseFile);
        const smoke = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'smoke' });
        const memory = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'memory' });

        const ungated = existsSync(baselinePath);
        const missing = await workspace.execute(bench, { graph, project: 'library', target: 'bench' }).catch((error: unknown) => error);
        const updated = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'update' });
        workspace.committed();
        const recorded = readFileSync(baselinePath, 'utf-8');
        const steady = await workspace.execute(bench, { graph, project: 'library', target: 'bench' });

        vi.stubEnv('FIXTURE_PYTEST_JSON', slowFile);
        const slowCheck = await workspace.execute(bench, { graph, project: 'library', target: 'bench' }).catch((error: unknown) => error);
        const slowUpdate = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'update' }).catch((error: unknown) => error);

        vi.stubEnv('FIXTURE_PYTEST_JSON', leakFile);
        const leakCheck = await workspace.execute(bench, { graph, project: 'library', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        const filteredUpdate = await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'update' }, { __unparsed__: ['-k', 'kernel'] }).catch((error: unknown) => error);
        const loggedArgs = readFileSync(argsLog, 'utf-8');
        const ledger = readFileSync(join(workspace.root, 'tests/benchmarks/ledger/decision.tsv'), 'utf-8');

        expect({
            baselinesDir: benchOptions.baselinesDir,
            ledgerPath: benchOptions.ledgerPath,
            ledgerRecordedRejection: ledger.includes('revert\tzero-tolerance') && ledger.includes('revert\tmedian-regression'),
            smoke: smoke.success,
            memory: memory.success,
            ungated,
            refusesMissing: refused(/committed count baseline/u)(missing),
            updated: updated.success,
            steady: steady.success,
            slowCheck: refused(/peak_bytes.*median-regression/u)(slowCheck),
            slowUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(slowUpdate),
            leakCheck: refused(/zero-tolerance/u)(leakCheck),
            filteredUpdate: refused(/not a partial one/u)(filteredUpdate),
            baselineUntouched: readFileSync(baselinePath, 'utf-8') === recorded,
            disabledRandomly: loggedArgs.includes('-p no:randomly -p no:timeout'),
            savedData: loggedArgs.includes('--benchmark-save-data'),
            memrayFlag: loggedArgs.includes('-p no:memray -p pytest_memray.plugin'),
            memorySelection: loggedArgs.includes('python_files=bench_*.py test_mem_*.py') && loggedArgs.includes('-m limit_memory or limit_leaks'),
            pinnedEnv: readFileSync(envLog, 'utf-8').trim(),
        }).toStrictEqual({
            baselinesDir: 'tests/benchmarks/baselines',
            ledgerPath: 'tests/benchmarks/ledger/decision.tsv',
            ledgerRecordedRejection: true,
            smoke: true,
            memory: true,
            ungated: false,
            refusesMissing: true,
            updated: true,
            steady: true,
            slowCheck: true,
            slowUpdate: true,
            leakCheck: true,
            filteredUpdate: true,
            baselineUntouched: true,
            disabledRandomly: true,
            savedData: true,
            memrayFlag: platform !== 'win32',
            memorySelection: true,
            pinnedEnv: '1|1|1|1|0',
        });
    });
});
