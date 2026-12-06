import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { createNodes } from '@rasm/nx-uv';
import { targetOptions, type Workspace } from '@rasm/testing/nx';
import { Array, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { BUILT, it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const uv = { createNodes };
const LIBRARY = {
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/library/src/library/__init__.py': 'def one() -> int:\n    return 1\n',
};
const APPLICATION = {
    'proj/application/pyproject.toml': `[project]\nname = "application"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["library"]\n\n[tool.uv.sources]\nlibrary = { workspace = true }\n${BUILT}`,
    'proj/application/src/application/__init__.py': 'from library import one\n\n\ndef two() -> int:\n    return one() + 1\n',
};
const VERSIONED = 'from packaging.version import Version\n\n\ndef parsed(text: str) -> Version:\n    return Version(text)\n';
const DECLARING = {
    'proj/declaring/pyproject.toml': `[project]\nname = "declaring"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["packaging"]\n${BUILT}`,
    'proj/declaring/src/declaring/__init__.py': VERSIONED,
};
const IMPORTING = {
    'proj/importing/pyproject.toml': `[project]\nname = "importing"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/importing/src/importing/__init__.py': VERSIONED,
};
const TESTED = { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' };
const WORDS = {
    'proj/words/pyproject.toml': `[project]\nname = "words"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/words/src/words/__init__.py': 'WORD = "one"\n',
};
const HELPER = {
    'proj/helper/pyproject.toml': `[project]\nname = "helper"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["words"]\n\n[tool.uv.sources]\nwords = { workspace = true }\n${BUILT}`,
    'proj/helper/src/helper/__init__.py': 'from words import WORD\n',
};
const CHECKS = {
    'proj/checks/pyproject.toml': `[project]\nname = "checks"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[project.entry-points."refurb.plugins"]\nchecks = "checks"\n${BUILT}`,
    'proj/checks/src/checks/__init__.py': 'NAME = "checks"\n',
};
const STUBS = {
    'proj/words-stubs/pyproject.toml': `[project]\nname = "words-stubs"\nversion = "0.1.0"\nrequires-python = ">=3.13"\nclassifiers = ["Typing :: Stubs Only"]\n${BUILT}`,
    'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: str\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const Commanded = Schema.Struct({ command: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspaced = (dev: readonly string[], sourced: readonly string[] = [], test: readonly string[] = []) => ({
    'pyproject.toml': `[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ${JSON.stringify(dev)}\ntest = ${JSON.stringify(test)}\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n\n[tool.uv.sources]\n${sourced.map((name) => `${name} = { workspace = true }\n`).join('')}`,
    ...LIBRARY,
});

const locked = (workspace: Workspace, files: Readonly<Record<string, string>>, folder = '.') => execFileSync(...workspace.write(files).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));

const benchmarked = (workspace: Workspace, folder: string) => {
    const files = workspaced([], [], ['pytest>=9']);
    locked(
        workspace,
        {
            ...LIBRARY,
            ...TESTED,
            [posix.join(folder, 'pyproject.toml')]: files['pyproject.toml'].replace('\n[tool.uv.workspace]', '\nbench = [{ include-group = "test" }, "pytest-benchmark==5.3.1"]\n\n[tool.uv.workspace]').replace('proj/*', posix.join(posix.relative(folder, '.'), 'proj/*')),
            'pytest.toml': '[pytest]\npython_files = ["*.py"]\n',
            'proj/library/tests/bench_library.py': 'from library import one\n\n\ndef test_bench(benchmark) -> None:\n    assert benchmark(one) == 1\n',
            'proj/hosted/pyproject.toml': '[project]\nname = "hosted"\nversion = "0.1.0"\n\n[tool.rasm.blender]\nmodes = ["case", "bench"]\n',
            'proj/hosted/case_blender.py': 'def test_blender():\n    assert False\n',
            'proj/hosted/bench_blender.py': 'def test_blender(benchmark):\n    assert False\n',
        },
        folder,
    );
    return workspace.graph(uv, { outputPath: '.artifacts/uv/{projectName}', benchmarkPath: '.artifacts/pytest-benchmark/{projectName}' });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('checker targets', () => {
    it.for([
        { case: 'at the Nx workspace root', folder: '.' },
        { case: 'in a nested folder, below the pytest configuration', folder: 'nested' },
    ])('runs the mypy check and the tests of a member of a uv root $case in one environment per dependency group under environmentPath, each tool cache beside them, and reuses each', async ({ folder }, { workspace, onTestFinished }) => {
        workspace.write({ ...Record.mapKeys({ ...workspaced(['mypy'], [], ['pytest>=8']), ...TESTED }, (file) => posix.join(folder, file)), 'pytest.toml': '[pytest]\n' });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const graph = await workspace.graph(uv, { environmentPath: 'tmp/environments/{projectName}' });

        const runs = [await workspace.run(graph, 'library', 'check--mypy'), await workspace.run(graph, 'library', 'test--pytest'), await workspace.run(graph, 'library', 'check--mypy'), await workspace.run(graph, 'library', 'test--pytest')];

        const kept = workspace.files('.venv');

        expect(runs.map(({ success }) => success)).toStrictEqual([true, true, true, true]);
        expect(['dev/pyvenv.cfg', 'test/pyvenv.cfg', '.mypy_cache/CACHEDIR.TAG', '.pytest_cache/CACHEDIR.TAG'].filter((file) => !kept.has(`tmp/environments/library/${file}`))).toStrictEqual([]);
    });

    it.for([
        { case: 'environments kept under environmentPath', options: { environmentPath: 'tmp/environments/{projectName}' } },
        { case: 'a temporary environment per run', options: {} },
    ])('fails the mypy check of a member importing a package only another member declares, after that member passed its own, in $case', async ({ options }, { workspace }) => {
        locked(workspace, { ...workspaced(['mypy']), ...DECLARING, ...IMPORTING });
        const graph = await workspace.graph(uv, options);

        const [declaring, importing] = [await workspace.run(graph, 'declaring', 'check--mypy'), await workspace.run(graph, 'importing', 'check--mypy')];

        expect([declaring.success, importing.success]).toStrictEqual([true, false]);
    });

    it('checks a uv root that is its only member with mypy and ty in one environment holding every package', async ({ workspace }) => {
        workspace.write({ 'solo/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[dependency-groups]\ndev = ["mypy", "ty"]\n`, 'solo/src/library/__init__.py': LIBRARY['proj/library/src/library/__init__.py'] });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'solo') }));
        const graph = await workspace.graph(uv, { environmentPath: 'tmp/environments/{projectName}' });

        const runs = [await workspace.run(graph, 'library', 'check--mypy'), await workspace.run(graph, 'library', 'check--ty')];

        expect([...runs.map(({ success }) => success), workspace.files('.venv').has('tmp/environments/library/dev/pyvenv.cfg')]).toStrictEqual([true, true, true]);
    });

    it('runs the mypy check of a member whose optional dependencies alone hold mypy, as uv run --all-extras installs every extra of the member', async ({ workspace }) => {
        locked(workspace, { ...workspaced([]), 'proj/library/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[project.optional-dependencies]\nlint = ["mypy"]\n` });
        const graph = await workspace.graph(uv);

        const result = await workspace.run(graph, 'library', 'check--mypy');

        expect(result.success).toBe(true);
    });

    it.for([
        { case: 'the test group installs the workspace package alone', dev: [], test: ['helper'], source: TESTED['proj/library/tests/test_library.py'] },
        { case: 'an earlier group installs the workspace package and the test group declares pytest directly', dev: ['helper'], test: ['pytest>=8', 'typing-extensions'], source: 'from typing_extensions import TypeAliasType\n\ndef test_type_alias() -> None:\n    assert TypeAliasType("Item", int).__value__ is int\n' },
    ])('runs pytest with the selected group when $case', async ({ dev, test, source }, { workspace }) => {
        locked(workspace, {
            ...workspaced(dev, ['helper'], test),
            'proj/library/tests/test_library.py': source,
            'proj/helper/pyproject.toml': `[project]\nname = "helper"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["pytest>=8"]\n`,
        });
        const graph = await workspace.graph(uv);

        const result = await workspace.run(graph, 'library', 'test--pytest');

        expect(result.success).toBe(true);
    });

    it('rejects a stale workspace lock before executing tests', async ({ workspace }) => {
        const files = workspaced([], [], ['pytest>=8']);
        locked(workspace, { ...files, ...APPLICATION, ...TESTED });
        const graph = await workspace.graph(uv);
        const before = await workspace.hashed(graph, 'library', 'test--pytest');

        const edited = await workspace.write({ 'proj/application/pyproject.toml': APPLICATION['proj/application/pyproject.toml'].replace('["library"]', '["library", "packaging"]') }).graph(uv);
        const after = await workspace.hashed(edited, 'library', 'test--pytest');
        const result = await workspace.run(edited, 'library', 'test--pytest');

        expect(after).not.toBe(before);
        expect(result.terminalOutput).toContain('lockfile');
        expect(result.success).toBe(false);
    });

    it.for(['.', 'nested'])('infers an uncached bench--pytest target storing under benchmarkPath, and no pytest target of a Blender-hosted member, with a uv root at %s', async (folder, { workspace }) => {
        const graph = await benchmarked(workspace, folder);

        const { command } = await targetOptions(Commanded, graph, 'library', 'bench--pytest');

        expect(command).toContain('--benchmark-autosave --benchmark-storage');
        expect([graph.nodes['library']?.data.targets?.['bench--pytest']?.cache, graph.nodes['hosted']?.data.root, Record.keys(graph.nodes['hosted']?.data.targets ?? {}).filter((name) => name.endsWith('--pytest'))]).toStrictEqual([false, 'proj/hosted', []]);
    });

    it.for(['.', 'nested'])('collects benchmarks separately from tests and stores their runs under benchmarkPath with a uv root at %s', async (folder, { workspace }) => {
        const graph = await benchmarked(workspace, folder);

        const test = await workspace.run(graph, 'library', 'test--pytest');
        vi.stubEnv('PYTEST_ADDOPTS', '--benchmark-disable');
        const bench = await workspace.run(graph, 'library', 'bench--pytest');

        expect(test.terminalOutput).toContain('1 passed');
        expect(bench.terminalOutput).toContain('1 passed');
        expect(bench.terminalOutput).not.toContain('Saved benchmark data');
        expect([test.success, bench.success, existsSync(join(workspace.root, '.artifacts/pytest-benchmark/library')), existsSync(join(workspace.root, folder, '.benchmarks'))]).toStrictEqual([true, true, true, false]);
    });

    it('fails when a discovered test file collects zero cases', async ({ workspace }) => {
        locked(workspace, { ...workspaced([], [], ['pytest>=8']), 'proj/library/tests/test_library.py': 'from library import one\n' });
        const graph = await workspace.graph(uv);

        const result = await workspace.run(graph, 'library', 'test--pytest');

        expect(result.terminalOutput).toContain('collected 0 items');
        expect(result.success).toBe(false);
    });

    it.for([
        { case: 'an empty pytest.toml', beside: { 'proj/library/pytest.toml': '' }, tested: true },
        { case: 'an empty .pytest.toml', beside: { 'proj/library/.pytest.toml': '' }, tested: true },
        { case: 'no pytest file', beside: {}, tested: false },
    ])('infers test--pytest ($tested) for a member whose tests match only the pytest default patterns, below a uv root whose python_files match none, with $case in the member root', async ({ beside, tested }, { workspace }) => {
        const files = workspaced(['pytest>=8']);
        locked(workspace, { ...files, ...TESTED, ...beside, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.pytest.ini_options]\npython_files = ["check_*.py"]\n` });

        const graph = await workspace.graph(uv);

        expect('test--pytest' in (graph.nodes['library']?.data.targets ?? {})).toBe(tested);
    });

    it('holds the members of a uv root and the group stating ty in the environment of its ty check, and no other group the root installs by default', async ({ workspace }) => {
        const files = workspaced(['ty'], [], ['iniconfig']);
        locked(workspace, { ...files, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.uv]\ndefault-groups = "all"\n` });
        const graph = await workspace.graph(uv, { environmentPath: 'tmp/environments/{projectName}' });

        const result = await workspace.run(graph, 'uv-tutorial', 'check--ty');

        const installed = new Set([...workspace.files('.venv')].filter((file) => file.startsWith('tmp/environments/uv-tutorial/dev/') && file.endsWith('.dist-info/METADATA')).map((file) => posix.basename(posix.dirname(file)).replace(/-[^-]+\.dist-info$/u, '')));

        expect([result.success, installed.has('ty'), installed.has('iniconfig')]).toStrictEqual([true, true, false]);
    });

    it('gives a uv root one ty check over every member, and no member its own', async ({ workspace }) => {
        locked(workspace, { ...workspaced(['ty']), ...APPLICATION });

        const graph = await workspace.graph(uv);
        const result = await workspace.run(graph, 'uv-tutorial', 'check--ty');

        expect([result.success, ...['uv-tutorial', 'library', 'application'].map((project) => 'check--ty' in (graph.nodes[project]?.data.targets ?? {}))]).toStrictEqual([true, true, false, false]);
    });

    it.for([
        { file: 'uv.toml', content: 'compile-bytecode = false\n' },
        { file: '.python-version', content: '3.13\n' },
        { file: '.python-versions', content: '3.13\n' },
    ])('changes the hash of a checker, of the lock check, and of a build after $file appears at the uv root', async ({ file, content }, { workspace }) => {
        locked(workspace, { ...workspaced(['mypy']), ...APPLICATION });
        const tasks = [
            { project: 'application', target: 'check--mypy' },
            { project: 'uv-tutorial', target: 'check--uv' },
            { project: 'application', target: 'build--uv' },
        ];
        const graph = await workspace.graph(uv);
        const before = await Promise.all(tasks.map(({ project, target }) => workspace.hashed(graph, project, target)));

        const edited = await workspace.write({ [file]: content }).graph(uv);

        const after = await Promise.all(tasks.map(({ project, target }) => workspace.hashed(edited, project, target)));

        expect(after.map((hash, index) => hash === before[index])).toStrictEqual([false, false, false]);
    });

    it('keeps the mypy hash of a member after a .python-version in the member root, whose minor uv run never picks', async ({ workspace }) => {
        locked(workspace, workspaced(['mypy']));
        const picked = () => execFileSync(...workspace.spawned('uv', ['run', '--no-active', '--quiet', 'python', '-c', 'import sys; print(sys.version_info[:2])'], { cwd: join(workspace.root, 'proj/library'), encoding: 'utf-8' }));
        const [before, interpreter] = [await workspace.hashed(await workspace.graph(uv), 'library', 'check--mypy'), picked()];

        const after = await workspace.hashed(await workspace.write({ 'proj/library/.python-version': '3.14\n' }).graph(uv), 'library', 'check--mypy');

        expect([picked(), after]).toStrictEqual([interpreter, before]);
    });

    it.for([
        { case: 'a mypy.ini in the member root', project: 'library', target: 'check--mypy', source: 'def one():\n    return 1\n', edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
        { case: 'a mypy table in the member manifest', project: 'library', target: 'check--mypy', source: 'def one():\n    return 1\n', edited: { 'proj/library/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[tool.mypy]\ndisallow_untyped_defs = true\n` } },
        { case: 'a ty.toml at the uv root', project: 'uv-tutorial', target: 'check--ty', source: 'def one() -> float:\n    return 1 / 0\n', edited: { 'ty.toml': '[rules]\ndivision-by-zero = "error"\n' } },
    ])('changes the $target hash and result of $project in the graph built before $case', async ({ project, target, source, edited }, { workspace }) => {
        locked(workspace, { ...workspaced(['mypy', 'ty']), 'proj/library/src/library/__init__.py': source });
        const graph = await workspace.graph(uv);
        const [before, passed] = [await workspace.hashed(graph, project, target), await workspace.run(graph, project, target)];

        await workspace.write(edited).graph(uv);

        const [after, failed] = [await workspace.hashed(graph, project, target), await workspace.run(graph, project, target)];

        expect([passed.success, failed.success, after === before]).toStrictEqual([true, false, false]);
    });

    it.for([
        { case: 'a mypy.ini appears in the folder refurb builds mypy from', project: 'library', target: 'check--refurb', files: workspaced(['refurb']), edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
        {
            case: 'an edit to a member manifest, which ty reads through uv and no createNodes pattern matches',
            project: 'uv-tutorial',
            target: 'check--ty',
            files: workspaced(['ty']),
            edited: { 'proj/library/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[project.urls]\nSource = "https://example.invalid"\n` },
        },
        { case: 'an edit to a dependency of a workspace member its dependency group installs', project: 'library', target: 'test--pytest', files: { ...workspaced(['pytest>=8', 'helper'], ['helper']), ...WORDS, ...HELPER, ...TESTED }, edited: { 'proj/words/src/words/__init__.py': 'WORD = "two"\n' } },
    ])('changes the hash of $project:$target after $case', async ({ project, target, files, edited }, { workspace }) => {
        locked(workspace, files);
        const before = await workspace.hashed(await workspace.graph(uv), project, target);

        const after = await workspace.hashed(await workspace.write(edited).graph(uv), project, target);

        expect(after).not.toBe(before);
    });

    it.for([
        {
            case: 'the source of a refurb plugin',
            edited: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' },
            changed: [
                { project: 'library', target: 'check--refurb', changes: true },
                { project: 'library', target: 'check--mypy', changes: false },
                { project: 'uv-tutorial', target: 'check--ty', changes: true },
            ],
        },
        {
            case: 'a stubs package',
            edited: { 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: int\n' },
            changed: [
                { project: 'library', target: 'check--refurb', changes: true },
                { project: 'library', target: 'check--mypy', changes: true },
                { project: 'uv-tutorial', target: 'check--ty', changes: true },
            ],
        },
    ])('changes the checker hashes as $changed after an edit to $case the dependency group of a member installs', async ({ edited, changed }, { workspace }) => {
        locked(workspace, { ...workspaced(['mypy', 'refurb', 'ty', 'checks', 'words-stubs'], ['checks', 'words-stubs']), ...CHECKS, ...STUBS });
        const graph = await workspace.graph(uv);
        const before = await Promise.all(changed.map(({ project, target }) => workspace.hashed(graph, project, target)));

        const edits = await workspace.write(edited).graph(uv);

        const after = await Promise.all(changed.map(({ project, target }) => workspace.hashed(edits, project, target)));

        expect(changed.map(({ project, target }, index) => ({ project, target, changes: after[index] !== before[index] }))).toStrictEqual(changed);
    });

    it('runs refurb without a mypy cache, as the mypy build refurb runs reads and writes none', async ({ workspace }) => {
        locked(workspace, workspaced(['refurb']));
        const graph = await workspace.graph(uv, { environmentPath: 'tmp/environments/{projectName}' });

        const result = await workspace.run(graph, 'library', 'check--refurb');

        expect(result.success).toBe(true);
        expect([...workspace.files('.venv')].filter((file) => file.includes('.mypy_cache/'))).toStrictEqual([]);
    });

    it('passes mypy the lowest Python minor the requires-python range of each member admits, as packaging.specifiers works it', async ({ workspace }) => {
        const ranges = { floored: '>=3.13', wildcard: '==3.13.*', compatible: '~=3.13.1', above: '>3.12', bounded: '>=3.13,<3.16', excluding: '!=3.14,>=3.13' };
        const members = Record.toEntries(ranges).flatMap(([name, range]): readonly (readonly [string, string])[] => [
            [`proj/${name}/pyproject.toml`, `[project]\nname = "${name}"\nversion = "0.1.0"\nrequires-python = "${range}"\n${BUILT}`],
            [`proj/${name}/src/${name}/__init__.py`, ''],
        ]);
        locked(workspace, { ...workspaced(['mypy']), ...Record.fromEntries(members) });

        const graph = await workspace.graph(uv);

        const options = await Promise.all(Record.keys(ranges).map((name) => targetOptions(Commanded, graph, name, 'check--mypy')));
        const floors = Array.zipWith(Record.keys(ranges), options, (name, { command }) => [name, /--python-version (?<minor>\S+)/u.exec(command)?.groups?.['minor']] as const);

        expect(Record.fromEntries(floors)).toStrictEqual({ floored: '3.13', wildcard: '3.13', compatible: '3.13', above: '3.12', bounded: '3.13', excluding: '3.13' });
    });

    it.for([
        { variable: 'PYTEST_ADDOPTS', value: '-k smoke', dev: ['pytest>=8'], tasks: [{ project: 'library', target: 'test--pytest' }] },
        {
            variable: 'MYPYPATH',
            value: 'stubs',
            dev: ['mypy', 'refurb'],
            tasks: [
                { project: 'library', target: 'check--mypy' },
                { project: 'library', target: 'check--refurb' },
            ],
        },
        { variable: 'TY_CONFIG_FILE', value: 'other.toml', dev: ['ty'], tasks: [{ project: 'uv-tutorial', target: 'check--ty' }] },
    ])('changes the hash of $tasks once $variable is set', async ({ variable, value, dev, tasks }, { workspace, onTestFinished }) => {
        locked(workspace, { ...workspaced(dev), ...TESTED });
        const graph = await workspace.graph(uv);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const before = await Promise.all(tasks.map(({ project, target }) => workspace.hashed(graph, project, target)));
        vi.stubEnv(variable, value);

        const after = await Promise.all(tasks.map(({ project, target }) => workspace.hashed(graph, project, target)));

        expect(after.map((hash, index) => hash === before[index])).toStrictEqual(tasks.map(() => false));
    });

    it('changes the pytest hash of a member in the graph built before a conftest.py in a folder above it', async ({ workspace }) => {
        locked(workspace, { ...workspaced(['pytest>=8']), ...TESTED });
        const graph = await workspace.graph(uv);
        const before = await workspace.hashed(graph, 'library', 'test--pytest');

        await workspace.write({ 'proj/conftest.py': '' }).graph(uv);

        const after = await workspace.hashed(graph, 'library', 'test--pytest');

        expect(after).not.toBe(before);
    });
});
