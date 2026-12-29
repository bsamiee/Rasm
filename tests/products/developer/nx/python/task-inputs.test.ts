import { execFileSync } from 'node:child_process';
import { symlinkSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import { runCommandsExecutor } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import { Record, String } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const ONE = 'def one() -> int:\n    return 1\n';
const TESTED = { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' };
const APPLICATION = { path: 'proj/application', table: { project: { dependencies: ['library'] }, tool: { uv: { sources: { library: { workspace: true } } } } } };

const it = test.extend('repository', { scope: 'file' }, async ({ fileWorkspace, manifests: { member, root }, lockFiles }) => {
    lockFiles(fileWorkspace, {
        ...root({ dev: ['mypy', 'refurb', 'ty', 'checks', 'words-stubs'], test: ['pytest>=8', 'helper'] }, { sources: ['checks', 'helper', 'words-stubs'] }),
        ...member('proj/library', {}, ONE),
        ...TESTED,
        'proj/library/README.md': '# library\n',
        ...member(APPLICATION.path, APPLICATION.table),
        ...member('proj/checks', { project: { 'entry-points': { 'refurb.plugins': { checks: 'checks' } } } }, 'NAME = "checks"\n'),
        ...member('proj/words', {}, 'WORD = "one"\n'),
        ...member('proj/helper', { project: { dependencies: ['words'] }, tool: { uv: { sources: { words: { workspace: true } } } } }, 'from words import WORD\n'),
        ...member('proj/words-stubs', { project: { classifiers: ['Typing :: Stubs Only'] } }),
        'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: str\n',
    });
    const graph = await fileWorkspace.graph(python);
    return { workspace: fileWorkspace, graph };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for<{ readonly file: string; readonly edit: string; readonly text: string | { readonly append: string }; readonly tasks: readonly (readonly [project: string, target: string, changes: boolean])[] }>([
    {
        file: '.python-version',
        edit: 'the interpreter the uv root pins',
        text: '3.13\n',
        tasks: [
            ['application', 'check--mypy', true],
            ['uv-tutorial', 'check--ty', true],
            ['uv-tutorial', 'check--uv', true],
            ['application', 'build', false],
        ],
    },
    { file: 'proj/library/mypy.ini', edit: 'the settings Refurb runs mypy with', text: '[mypy]\ndisallow_untyped_defs = True\n', tasks: [['library', 'check--refurb', true]] },
    {
        file: 'proj/library/pyproject.toml',
        edit: 'a member manifest, which ty and the lock check read through uv',
        text: { append: '\n[project.urls]\nSource = "https://example.invalid"\n' },
        tasks: [
            ['uv-tutorial', 'check--ty', true],
            ['uv-tutorial', 'check--uv', true],
        ],
    },
    { file: 'proj/application/pyproject.toml', edit: 'the manifest of a sibling', text: { append: '\n[project.urls]\nSource = "https://example.invalid"\n' }, tasks: [['library', 'test', true]] },
    { file: 'proj/library/README.md', edit: 'the README of the member', text: { append: 'updated\n' }, tasks: [['library', 'test', false]] },
    { file: 'proj/conftest.py', edit: 'a conftest.py in a folder above the member', text: '', tasks: [['library', 'test', true]] },
    { file: 'proj/words/src/words/__init__.py', edit: 'a source its test group installs through another member', text: { append: 'WORD = "two"\n' }, tasks: [['library', 'test', true]] },
    {
        file: 'proj/checks/src/checks/__init__.py',
        edit: 'a plugin Refurb alone loads',
        text: { append: 'NAME = "renamed"\n' },
        tasks: [
            ['library', 'check--refurb', true],
            ['library', 'check--mypy', false],
        ],
    },
    {
        file: 'proj/words-stubs/src/words-stubs/__init__.pyi',
        edit: 'a stub-only package',
        text: { append: 'WORD: int\n' },
        tasks: [
            ['library', 'check--mypy', true],
            ['library', 'test', false],
        ],
    },
])('hashes apart the tasks that read $edit', async ({ file, text, tasks }, { repository: { workspace, graph } }) => {
    const hashes = (current: typeof graph) => Promise.all(tasks.map(([project, target]) => workspace.hashed({ graph: current, project, target })));
    const before = await hashes(graph);
    const after = await workspace.withEdit(file, text, async () => hashes(await workspace.graph(python)));

    expect(after.map((hash, index) => hash !== before[index])).toStrictEqual(tasks.map((task) => task[2]));
});

it.for([
    ['PYTEST_ADDOPTS', '-k fast'],
    ['UV_PYTHON_PREFERENCE', 'only-managed'],
] as const)('hashes the pytest task of a member apart once %s changes', async ([name, value], { repository: { workspace, graph } }) => {
    const task = { graph, project: 'library', target: 'test' };
    const before = await workspace.hashed(task);

    vi.stubEnv(name, value);

    await expect(workspace.hashed(task)).resolves.not.toStrictEqual(before);
});

it('keeps the check hash when the python on PATH changes while UV_PYTHON names the interpreter', async ({ repository: { workspace, graph }, scratch }) => {
    vi.stubEnv('UV_PYTHON', execFileSync(...workspace.spawned('uv', ['python', 'find', '--system'], { encoding: 'utf-8' })).trim());
    const task = { graph, project: 'library', target: 'check--mypy' };
    const before = await workspace.hashed(task);

    workspace.commands({ python: 'exit 1' }, { folder: scratch('python-') });

    await expect(workspace.hashed(task)).resolves.toStrictEqual(before);
});

test('keeps the check hash of a member after a .python-version in its folder, whose minor uv run never picks', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy'] }), ...member('proj/library', {}, ONE) });
    const picked = () => execFileSync(...workspace.spawned('uv', ['run', '--no-active', '--quiet', 'python', '-c', 'import sys; print(sys.version_info[:2])'], { cwd: join(workspace.root, 'proj/library'), encoding: 'utf-8' }));
    const before = [picked(), await workspace.hashed({ graph: await workspace.graph(python), project: 'library', target: 'check' })];

    const graph = await workspace.write({ 'proj/library/.python-version': '3.14\n' }).graph(python);

    expect([picked(), await workspace.hashed({ graph, project: 'library', target: 'check' })]).toStrictEqual(before);
});

test('hashes the build of a member apart after an edit to each file uv packs into its sdist', async ({ workspace, lock, member }) => {
    lock({ 'pyproject.toml': { tool: { uv: { workspace: { members: ['proj/*'] } } } }, ...member('proj/my-lib', { project: { readme: 'README.md' } }, ONE), 'proj/my-lib/README.md': '# my-lib\n' });
    const task = { project: 'my-lib', target: 'build' };
    const graph = await workspace.graph(python);
    const sources = workspace.files();
    await workspace.execute(runCommandsExecutor, { graph, ...task });
    const packed = Iterator.from(String.linesIterator(execFileSync(...workspace.spawned('tar', ['-tzf', 'dist/my_lib-0.1.0.tar.gz'], { encoding: 'utf-8' }))))
        .map((entry) => entry.replace('my_lib-0.1.0/', 'proj/my-lib/'))
        .filter((file) => sources.has(file))
        .toArray();
    const edits = { 'proj/my-lib/README.md': '# Updated library\n', 'proj/my-lib/pyproject.toml': '\n[tool.fixture]\nactive = true\n', 'proj/my-lib/src/my_lib/__init__.py': '\nVALUE = 37\n' };

    expect(packed.toSorted()).toStrictEqual(Record.keys(edits).toSorted());

    const original = await workspace.hashed({ graph, ...task });
    const hashes = await Array.fromAsync(Record.toEntries(edits), ([file, changed]) => workspace.withEdit(file, { append: `\n${changed}` }, async () => workspace.hashed({ graph: await workspace.graph(python), ...task })));

    expect(new Set([original, ...hashes]).size).toBe(packed.length + 1);
});

test('hashes the sources behind editable links and PEP 561 markers in the checks of the members reaching them', async ({ workspace, write, lock, root, member }) => {
    lock({
        ...root({ dev: ['mypy'] }),
        ...member('proj/library', { tool: { hatch: { build: { 'dev-mode-dirs': ['../../editable paths'] } } } }, ONE),
        ...member(APPLICATION.path, APPLICATION.table),
        ...member('proj/words'),
        'sources/first/__init__.py': 'VALUE = 1\n',
        'sources/first/README.md': '# first\n',
        'sources/second/__init__.py': 'VALUE = 2\n',
        'editable paths/.gitkeep': '',
    });
    const link = join(workspace.root, 'editable paths/library');
    symlinkSync(join(workspace.root, 'sources/first'), link, 'junction');
    const hashes = async () => {
        const graph = await workspace.graph(python);
        return Promise.all(['library', 'application', 'words'].map((project) => workspace.hashed({ graph, project, target: 'check' })));
    };
    const before = await hashes();

    symlinkSync(join(workspace.root, 'sources/second'), join(workspace.root, 'sources/first/nested'), 'junction');
    const nested = await hashes();
    write({ 'sources/first/README.md': '# updated\n' });
    const documented = await hashes();
    write({ 'sources/first/__init__.py': 'VALUE = 3\n' });
    const edited = await hashes();
    unlinkSync(link);
    symlinkSync(join(workspace.root, 'sources/second'), link, 'junction');
    write({ 'editable paths/.relinked': '' });
    const relinked = await hashes();
    write({ 'proj/library/src/library/py.typed': '' });
    const withMarker = await hashes();

    expect([nested, documented]).toStrictEqual([before, before]);
    expect([...[edited, relinked].map((after, index) => after.map((hash, project) => hash !== [before, edited][index]?.[project])), withMarker[0] !== relinked[0]]).toStrictEqual([[true, true, false], [true, true, false], true]);
});

test('hashes the check of a uv root apart after a source edit in its nested member, and not after a README edit there', async ({ workspace, lock, member }) => {
    lock(
        {
            'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*", "!{projectRoot}/README.md"] } }',
            'nested/owner/pyproject.toml': { project: { name: 'owner', version: '0.1.0', 'requires-python': '>=3.13' }, 'dependency-groups': { dev: ['ty'] }, tool: { uv: { workspace: { members: ['child'] } } } },
            ...member('nested/owner/child', {}, 'VALUE = 1\n'),
            'nested/owner/child/README.md': '# child\n',
        },
        'nested/owner',
    );
    const [before, documented, edited] = await workspace.hashes(python, { project: 'owner', target: 'check' }, { 'nested/owner/child/README.md': '# updated\n' }, { 'nested/owner/child/src/child/__init__.py': 'VALUE = 2\n' });

    expect([documented === before, edited === before]).toStrictEqual([true, false]);
});

test('keeps the check and test hashes of a member after an edit inside a uv workspace nested in its folder', async ({ workspace, write, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy', 'vulture', 'pytest>=8'] }), ...member('proj/library', {}, ONE), ...TESTED });
    lock({ ...member('proj/library/foreign', { tool: { uv: { workspace: { members: [] } } } }, 'X = 1\n') }, 'proj/library/foreign');
    const hashed = async () => {
        const graph = await workspace.graph(python);
        return Promise.all(['check', 'test'].map((target) => workspace.hashed({ graph, project: 'library', target })));
    };
    const before = await hashed();

    write({ 'proj/library/foreign/src/foreign/__init__.py': 'X = 2\n' });

    await expect(hashed()).resolves.toStrictEqual(before);
});
