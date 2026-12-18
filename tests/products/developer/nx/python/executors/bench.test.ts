import { readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import python from '@rasm/nx-python';
import { bench } from '@rasm/nx-python/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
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
const GROUPS = { test: ['pytest>=9', 'pytest-timeout'], bench: [{ 'include-group': 'test' }, 'pytest-benchmark==5.3.1', 'bench-support'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for(['.', 'nested'])('measures the benchmarks of a member with the pytest plugins its bench group installs, under a uv root at %s', { timeout: 120_000 }, async (folder, { workspace, lock, root, member }) => {
    lock(
        {
            ...Record.mapKeys(root(GROUPS, { sources: ['bench-support'], uv: { workspace: { members: [posix.join(posix.relative(folder, '.'), 'proj/*')] } } }), (file) => posix.join(folder, file)),
            ...member('proj/library', {}, ONE),
            ...member('proj/bench-support', { project: { 'entry-points': { pytest11: { bench_support: 'bench_support' } } } }, 'import pytest\n\n\n@pytest.fixture\ndef bench_probe() -> int:\n    return 17\n'),
            ...BENCHED,
        },
        folder,
    );
    const graph = await workspace.graph(python, OPTIONS);
    const task = { graph, project: 'library', target: 'bench' };

    await expect(workspace.execute(bench, { ...task, configuration: 'smoke' })).resolves.toMatchObject({ success: true });
    await expect(workspace.execute(bench, task)).resolves.toMatchObject({ success: true });
    expect(Schema.decodeSync(Suite.Json)(readFileSync(join(workspace.root, '.artifacts/pytest-benchmark/library/library.suite.json'), 'utf-8'))).toHaveProperty('suite', 'library');
});

test.for([
    { environment: 'the pinned defaults', overrides: {}, received: '1|1|1|0|' },
    { environment: 'target overrides', overrides: { env: { OMP_NUM_THREADS: '4', CUSTOM: 'custom' } }, received: '1|4|1|0|custom' },
])('runs pytest on one thread with a fixed hash seed under $environment', async ({ overrides, received }, { workspace, lock, root, member }) => {
    lock({ ...root(GROUPS, { sources: ['bench-support'] }), ...member('proj/library', {}, ONE), ...member('proj/bench-support'), ...BENCHED });
    workspace.commands({ uv: `printf '%s|%s|%s|%s|%s' "$VECLIB_MAXIMUM_THREADS" "$OMP_NUM_THREADS" "$OPENBLAS_NUM_THREADS" "$PYTHONHASHSEED" "$CUSTOM" > environment.txt` });
    const graph = await workspace.graph(python, OPTIONS);

    await workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'smoke' }, overrides);

    expect(readFileSync(join(workspace.root, 'environment.txt'), 'utf-8')).toBe(received);
});

test('refuses a paired run given forwarded pytest arguments, which would compare part of the suite', async ({ workspace, lock, root, member }) => {
    lock({ ...root(GROUPS, { sources: ['bench-support'] }), ...member('proj/library', {}, ONE), ...member('proj/bench-support'), ...BENCHED });
    const graph = await workspace.graph(python, OPTIONS);

    await expect(workspace.execute(bench, { graph, project: 'library', target: 'bench', configuration: 'paired' }, { baseRef: 'HEAD', __unparsed__: ['-k', 'kernel'] })).rejects.toSatisfy(matchError(/paired timing requires complete benchmark coverage/v));
});
