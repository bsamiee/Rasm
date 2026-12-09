import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import type { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, type Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const built = `\n[build-system]\nrequires = ["uv_build==${execFileSync('uv', ['self', 'version', '--short', '--color', 'never'], { encoding: 'utf-8' }).trim()}"]\nbuild-backend = "uv_build"\n`;

const library = {
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${built}`,
    'proj/library/src/library/__init__.py': 'def one() -> int:\n    return 1\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const uv = {
    built,
    library,
    application: {
        'proj/application/pyproject.toml': `[project]\nname = "application"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["library"]\n\n[tool.uv.sources]\nlibrary = { workspace = true }\n${built}`,
        'proj/application/src/application/__init__.py': 'from library import one\n\n\ndef two() -> int:\n    return one() + 1\n',
    },
    tested: { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' },
    workspace: (dev: readonly string[], sourced: readonly string[] = [], testing: readonly string[] = []) => ({
        'pyproject.toml': `[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ${Formatter.formatJson(dev)}\ntest = ${Formatter.formatJson(testing)}\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n\n[tool.uv.sources]\n${sourced.map((name) => `${name} = { workspace = true }\n`).join('')}`,
        ...library,
    }),
    lock: (workspace: Workspace, files: Record.ReadonlyRecord<string, string>, folder = '.') => execFileSync(...workspace.write(files).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uv };
