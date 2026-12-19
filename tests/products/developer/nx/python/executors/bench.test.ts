import { readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { Record, Schema } from 'effect';
import { expect } from 'vitest';
import { test } from '#/uv-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ONE = 'def one() -> int:\n    return 1\n';
const OPTIONS = { benchmarkPath: '.artifacts/pytest-benchmark/{projectName}' };
const BENCHED = {
    'pytest.toml': '[pytest]\npython_files = ["*.py"]\nstrict = true\ntimeout = "30"\n',
    'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n',
    'proj/library/tests/bench_library.py': 'from library import one\n\n\ndef test_bench(benchmark, bench_probe) -> None:\n    assert benchmark(bytes, one() + bench_probe) == bytes(18)\n',
};
const SUPPORT = [{ project: { 'entry-points': { pytest11: { bench_support: 'bench_support' } } } }, 'import pytest\n\n\n@pytest.fixture\ndef bench_probe() -> int:\n    return 17\n'] as const;
const RESTORED = { npm: 'exit 0', npx: 'exit 0' };
const GROUPS = { test: ['pytest>=9', 'pytest-timeout'], bench: [{ 'include-group': 'test' }, 'pytest-benchmark==5.3.1', 'bench-support'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for(['.', 'nested'])('compares the benchmarks of a member with the merge base through the pytest plugins its bench group installs, under a uv root at %s', { timeout: 120_000 }, async (folder, { workspace, lock, root, member }) => {
    lock({ ...Record.mapKeys(root(GROUPS, { sources: ['bench-support'], uv: { workspace: { members: [posix.join(posix.relative(folder, '.'), 'proj/*')] } } }), (file) => posix.join(folder, file)), ...member('proj/library', {}, ONE), ...member('proj/bench-support', ...SUPPORT), ...BENCHED }, folder);
    workspace.commands(RESTORED);
    const graph = await workspace.graph(python, OPTIONS);
    workspace.committed();

    await expect(workspace.execute(bench, { graph, project: 'library', target: 'bench' })).resolves.toMatchObject({ success: true });

    const { base, head } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Suite })))(readFileSync(join(workspace.root, '.artifacts/pytest-benchmark/library/library.suite.json'), 'utf-8'));

    expect([base, head].map(({ ecosystem, suite, benchmarks }) => [ecosystem, suite, benchmarks.length])).toStrictEqual([
        ['python', 'library', 1],
        ['python', 'library', 1],
    ]);
});

test.for([
    { environment: 'the pinned defaults', overrides: {}, received: '1|1|1|0|' },
    { environment: 'target overrides', overrides: { env: { OMP_NUM_THREADS: '4', CUSTOM: 'custom' } }, received: '1|4|1|0|custom' },
])('runs pytest on one thread with a fixed hash seed under $environment', async ({ overrides, received }, { workspace, lock, root, member }) => {
    lock({ ...root(GROUPS, { sources: ['bench-support'] }), ...member('proj/library', {}, ONE), ...member('proj/bench-support', ...SUPPORT), ...BENCHED });
    workspace.commands({ ...RESTORED, uv: `printf '%s|%s|%s|%s|%s' "$VECLIB_MAXIMUM_THREADS" "$OMP_NUM_THREADS" "$OPENBLAS_NUM_THREADS" "$PYTHONHASHSEED" "$CUSTOM" > environment.txt\nPATH="\${PATH#*:}" exec uv "$@"` });
    const graph = await workspace.graph(python, OPTIONS);
    workspace.committed();

    await expect(workspace.execute(bench, { graph, project: 'library', target: 'bench' }, overrides)).resolves.toMatchObject({ success: true });

    expect(readFileSync(join(workspace.root, 'environment.txt'), 'utf-8')).toBe(received);
});
