import { execFileSync } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { execute as runExecutor } from '@rasm/nx/executors/run';
import { type Workspace, it as workspaced } from '@rasm/testing/nx';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const version = execFileSync('uv', ['self', 'version', '--short', '--color', 'never'], { encoding: 'utf-8' }).trim();
const BUILT = `\n[build-system]\nrequires = ["uv_build==${version}"]\nbuild-backend = "uv_build"\n`;

const LIBRARY = {
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/library/src/library/__init__.py': 'def one() -> int:\n    return 1\n',
};

const APPLICATION = {
    'proj/application/pyproject.toml': `[project]\nname = "application"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["library"]\n\n[tool.uv.sources]\nlibrary = { workspace = true }\n${BUILT}`,
    'proj/application/src/application/__init__.py': 'from library import one\n\n\ndef two() -> int:\n    return one() + 1\n',
};

const TESTED = { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacedUv = (dev: readonly string[], sourced: readonly string[] = [], test: readonly string[] = []) => ({
    'pyproject.toml': `[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ${JSON.stringify(dev)}\ntest = ${JSON.stringify(test)}\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n\n[tool.uv.sources]\n${sourced.map((name) => `${name} = { workspace = true }\n`).join('')}`,
    ...LIBRARY,
});

const locked = (workspace: Workspace, files: Readonly<Record<string, string>>, folder = '.') => execFileSync(...workspace.write(files).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));

const runCheck = (workspace: Workspace, graph: ProjectGraph, project: string, target: string) =>
    workspace
        .execute(runExecutor, graph, project, target)
        .then(() => true)
        .catch(() => false);

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('temporary', { auto: true }, ({ workspace }, { onCleanup }) => {
    const folder = join(workspace.root, 'tmp', 'temporary');
    mkdirSync(folder, { recursive: true });
    vi.stubEnv('TMPDIR', folder);
    onCleanup(() => {
        vi.unstubAllEnvs();
    });
    return folder;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { APPLICATION, BUILT, it, LIBRARY, locked, runCheck, TESTED, workspacedUv };
