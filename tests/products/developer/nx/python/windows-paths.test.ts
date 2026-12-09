import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import python from '@rasm/nx-python';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON = {
    'python/pyproject.toml': '[project]\nname = "root"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ["pytest>=8"]\n\n[tool.uv.workspace]\nmembers = ["libs/app", "libs/middle", "libs/deep/core"]\n',
    'python/libs/app/pyproject.toml': `[project]\nname = "app"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["middle"]\n\n[tool.uv.sources]\nmiddle = { workspace = true }\n${uv.built}`,
    'python/libs/app/tests/test_app.py': 'def test_app() -> None:\n    assert True\n',
    'python/libs/middle/pyproject.toml': `[project]\nname = "middle"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["core"]\n\n[tool.uv.sources]\ncore = { workspace = true }\n${uv.built}`,
    'python/libs/deep/core/pyproject.toml': `[project]\nname = "core"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'other/pyproject.toml': '[tool.uv.workspace]\nmembers = ["cli", "sdk"]\n',
    'other/cli/pyproject.toml': '[project]\nname = "cli"\nversion = "0.1.0"\ndependencies = ["sdk"]\n\n[tool.uv.sources]\nsdk = { workspace = true }\n',
    'other/sdk/pyproject.toml': '[project]\nname = "sdk"\nversion = "0.1.0"\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-python under Windows path separators', () => {
    test('hands Nx posix roots, inputs, outputs, and working folders for nested members and a parent-relative output folder', async ({ workspace }) => {
        ['python', 'other'].forEach((folder) => {
            execFileSync(...workspace.write(PYTHON).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
        });

        const graph = await workspace.graph(python, { outputPath: '.artifacts/uv/{projectName}' });

        expect(Record.fromEntries(Record.values(graph.nodes).map(({ name, data }) => [name, data.root] as const))).toStrictEqual({ app: 'python/libs/app', cli: 'other/cli', core: 'python/libs/deep/core', middle: 'python/libs/middle', other: 'other', root: 'python', sdk: 'other/sdk' });
        expect(Workspace.unportable(graph)).toStrictEqual([]);
    });
});
