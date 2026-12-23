import python from '@rasm/nx-python';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [TESTS] ---------------------------------------------------------------------------

test('hands Nx forward-slash roots, inputs, outputs, and folders for nested members of two uv workspaces', async ({ workspace, lock, member }) => {
    lock(
        {
            'python/pyproject.toml': { project: { name: 'root', version: '0.1.0', 'requires-python': '>=3.13' }, 'dependency-groups': { dev: ['pytest>=8'] }, tool: { uv: { workspace: { members: ['libs/app', 'libs/middle', 'libs/deep/core'] } } } },
            ...member('python/libs/app', { project: { dependencies: ['middle'] }, tool: { uv: { sources: { middle: { workspace: true } } } } }),
            'python/libs/app/tests/test_app.py': 'def test_app() -> None:\n    assert True\n',
            ...member('python/libs/middle', { project: { dependencies: ['core'] }, tool: { uv: { sources: { core: { workspace: true } } } } }),
            ...member('python/libs/deep/core'),
        },
        'python',
    );
    lock(
        {
            'other/pyproject.toml': { tool: { uv: { workspace: { members: ['cli', 'sdk'] } } } },
            'other/cli/pyproject.toml': { project: { name: 'cli', version: '0.1.0', dependencies: ['sdk'] }, tool: { uv: { sources: { sdk: { workspace: true } } } } },
            'other/sdk/pyproject.toml': { project: { name: 'sdk', version: '0.1.0' } },
        },
        'other',
    );

    const graph = await workspace.graph(python, { outputPath: '.artifacts/uv/{projectName}' });

    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ app: 'python/libs/app', cli: 'other/cli', core: 'python/libs/deep/core', middle: 'python/libs/middle', other: 'other', root: 'python', sdk: 'other/sdk' });
    expect(Workspace.unportable(graph)).toStrictEqual([]);
});
