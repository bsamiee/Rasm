import { readFileSync } from 'node:fs';
import { basename, join, posix } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { Record, Schema } from 'effect';
import { expect } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const OPTIONS = { benchmarkPath: '.artifacts/pytest-benchmark/{projectName}' };
const BENCHED = {
    'pytest.toml': '[pytest]\npython_files = ["*.py"]\nstrict = true\ntimeout = "30"\n',
    'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n',
    'proj/library/tests/bench_library.py':
        'from library import one\n\n\ndef test_bench(benchmark, bench_probe) -> None:\n    result = benchmark.pedantic(bytes, args=(one() + bench_probe,), rounds=12, warmup_rounds=3, iterations=100)\n    assert result == bytes(18)\n    benchmark.extra_info["payload_bytes"] = len(result)\n',
};
const SUPPORT = [{ project: { 'entry-points': { pytest11: { bench_support: 'bench_support' } } } }, 'import pytest\n\n\n@pytest.fixture\ndef bench_probe() -> int:\n    return 17\n'] as const;
const GROUPS = { test: ['pytest>=9', 'pytest-timeout'], bench: [{ 'include-group': 'test' }, 'pytest-benchmark==5.3.1', 'bench-support'] };

// --- [TESTS] ---------------------------------------------------------------------------

test.concurrent.for([
    { folder: '.', overrides: {}, received: '1|1|1|0|' },
    { folder: 'nested', overrides: { env: { OMP_NUM_THREADS: '4', PYTHONHASHSEED: '42', CUSTOM: 'custom' } }, received: '1|4|1|42|custom' },
])('compares both trees with the locked pytest plugins and thread environment under a uv root at $folder', { timeout: 120_000 }, async ({ folder, overrides, received }, { workspace, lock, root, member }) => {
    lock(
        {
            ...Record.mapKeys(root(GROUPS, { sources: ['bench-support'], uv: { workspace: { members: [posix.join(posix.relative(folder, '.'), 'proj/*')] } } }), (file) => posix.join(folder, file)),
            ...member('proj/library', {}, 'def one() -> int:\n    return 1\n'),
            ...member('proj/bench-support', ...SUPPORT),
            ...BENCHED,
        },
        folder,
    );
    const graph = await workspace.graph(python, OPTIONS);
    const transcript = join(workspace.root, 'environment.txt');
    const task = { graph, project: 'library', target: 'bench' };
    workspace.nested(task).commands({ uv: `printf '%s\t%s|%s|%s|%s|%s\n' "$PWD" "$VECLIB_MAXIMUM_THREADS" "$OMP_NUM_THREADS" "$OPENBLAS_NUM_THREADS" "$PYTHONHASHSEED" "$CUSTOM" >> '${transcript}'\nPATH="\${PATH#*:}" exec uv "$@"` });
    workspace.committed();

    await expect(workspace.execute(bench, task, { alpha: 0.5, tailRatio: 0, ...overrides })).resolves.toMatchObject({ success: true });

    const { base, head } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Suite })))(readFileSync(join(workspace.root, '.artifacts/pytest-benchmark/library/library.suite.json'), 'utf-8'));

    const expected = { ecosystem: 'python', suite: 'library', cases: [{ name: 'bench_library.py::test_bench', unit: 'ns', payloads: new Set([18]) }] };

    expect([base, head].map(({ ecosystem, suite, benchmarks }) => ({ ecosystem, suite, cases: benchmarks.map(({ name, metrics }) => ({ name: basename(name), unit: metrics['wall_ns']?.unit, payloads: new Set(metrics['payload_bytes']?.samples) })) }))).toStrictEqual([expected, expected]);

    const observed = readFileSync(transcript, 'utf-8')
        .trimEnd()
        .split('\n')
        .map((line) => line.split('\t'));

    expect([new Set(observed.map(([cwd]) => cwd === join(workspace.root, folder))), new Set(observed.map(([, env]) => env))]).toStrictEqual([new Set([true, false]), new Set([received])]);
});
