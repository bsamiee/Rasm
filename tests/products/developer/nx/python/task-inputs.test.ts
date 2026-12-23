import { execFileSync } from 'node:child_process';
import { readFileSync, symlinkSync, unlinkSync } from 'node:fs';
import { join, posix } from 'node:path';
import { runCommandsExecutor } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Record, String } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const ONE = 'def one() -> int:\n    return 1\n';
const TESTED = { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' };
const APPLICATION = { path: 'proj/application', table: { project: { dependencies: ['library'] }, tool: { uv: { sources: { library: { workspace: true } } } } }, source: '' };
const CHECKS = { path: 'proj/checks', table: { project: { 'entry-points': { 'refurb.plugins': { checks: 'checks' } } } }, source: 'NAME = "checks"\n' };

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    ...[
        { project: 'application', target: 'check--python' },
        { project: 'uv-tutorial', target: 'check--python' },
        { project: 'application', target: 'build' },
    ].map((task) => ({ edit: '.python-version appears at the uv root', groups: { dev: ['mypy'] }, members: [APPLICATION], ...task, appended: { '.python-version': '3.13\n' }, changes: true })),
    { edit: 'mypy.ini appears in the member Refurb runs mypy from', groups: { dev: ['refurb'] }, project: 'library', target: 'check--python', appended: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' }, changes: true },
    { edit: 'a member manifest, which ty reads through uv, gains a table', groups: { dev: ['ty'] }, project: 'uv-tutorial', target: 'check--python', appended: { 'proj/library/pyproject.toml': '\n[project.urls]\nSource = "https://example.invalid"\n' }, changes: true },
    { edit: 'a sibling manifest gains a table', groups: { test: ['pytest>=8'] }, members: [APPLICATION], files: TESTED, project: 'library', target: 'test', appended: { 'proj/application/pyproject.toml': '\n[project.urls]\nSource = "https://example.invalid"\n' }, changes: true },
    { edit: 'the member README', groups: { test: ['pytest>=8'] }, files: { ...TESTED, 'proj/library/README.md': '# library\n' }, project: 'library', target: 'test', appended: { 'proj/library/README.md': 'updated\n' }, changes: false },
    { edit: 'a conftest.py in a folder above the member', groups: { test: ['pytest>=8'] }, files: TESTED, project: 'library', target: 'test', appended: { 'proj/conftest.py': '' }, changes: true },
    {
        edit: 'a source of a member the member installs through its dependency group',
        groups: { dev: ['pytest>=8', 'helper'] },
        sources: ['helper'],
        members: [
            { path: 'proj/words', source: 'WORD = "one"\n' },
            { path: 'proj/helper', table: { project: { dependencies: ['words'] }, tool: { uv: { sources: { words: { workspace: true } } } } }, source: 'from words import WORD\n' },
        ],
        files: TESTED,
        project: 'library',
        target: 'test',
        appended: { 'proj/words/src/words/__init__.py': 'WORD = "two"\n' },
        changes: true,
    },
    ...[
        { edit: 'a Refurb plugin a mypy-only check never loads', checker: 'mypy', changes: false },
        { edit: 'a Refurb plugin the Refurb check loads', checker: 'refurb', changes: true },
    ].map(({ edit, checker, changes }) => ({ edit, groups: { dev: [checker, 'checks'] }, sources: ['checks'], members: [CHECKS], project: 'library', target: 'check--python', appended: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' }, changes })),
    ...[
        { target: 'check--python', changes: true },
        { target: 'test', changes: false },
    ].map(({ target, changes }) => ({
        edit: 'a stub-only package',
        groups: { dev: ['mypy', 'pytest>=8', 'words-stubs'] },
        sources: ['words-stubs'],
        members: [{ path: 'proj/words-stubs', table: { project: { classifiers: ['Typing :: Stubs Only'] } }, source: '' }],
        files: { ...TESTED, 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: str\n' },
        project: 'library',
        target,
        appended: { 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: int\n' },
        changes,
    })),
])('hashes $project:$target apart after an edit to $edit: $changes', async (scenario, { workspace, write, lock, root, member }) => {
    const { groups, members = [], project, target, appended, changes } = scenario;
    lock({ ...root(groups, 'sources' in scenario ? { sources: scenario.sources ?? [] } : {}), ...member('proj/library', {}, ONE), ...Record.fromEntries(members.flatMap(({ path, table, source }) => Record.toEntries(member(path, table, source)))), ...('files' in scenario && scenario.files) });
    const before = await workspace.hashed({ graph: await workspace.graph(python), project, target });
    const edits: Record.ReadonlyRecord<string, string> = appended;

    const graph = await write(Record.map(edits, (text, file) => `${readFileSync(join(workspace.root, file), { encoding: 'utf-8', flag: 'a+' })}${text}`)).graph(python);

    expect((await workspace.hashed({ graph, project, target })) !== before).toBe(changes);
});

test.for([
    ['PYTEST_ADDOPTS', '-k fast'],
    ['UV_PYTHON_PREFERENCE', 'only-managed'],
] as const)('hashes the pytest task of a member apart once %s changes', async ([name, value], { workspace, lock, root, member }) => {
    lock({ ...root({ test: ['pytest>=8'] }), ...member('proj/library', {}, ONE), ...TESTED });
    const task = { graph: await workspace.graph(python), project: 'library', target: 'test' };
    const before = await workspace.hashed(task);

    vi.stubEnv(name, value);

    await expect(workspace.hashed(task)).resolves.not.toBe(before);
});

test('keeps the check hash when the python on PATH changes while UV_PYTHON names the interpreter', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy'] }), ...member('proj/library', {}, ONE) });
    vi.stubEnv('UV_PYTHON', execFileSync(...workspace.spawned('uv', ['python', 'find', '--system'], { encoding: 'utf-8' })).trim());
    const task = { graph: await workspace.graph(python), project: 'library', target: 'check--python' };
    const before = await workspace.hashed(task);

    workspace.commands({ python: 'exit 1' }, { folder: join('tmp', 'bin') });

    await expect(workspace.hashed(task)).resolves.toBe(before);
});

test('keeps the check hash of a member after a .python-version in its folder, whose minor uv run never picks', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy'] }), ...member('proj/library', {}, ONE) });
    const picked = () => execFileSync(...workspace.spawned('uv', ['run', '--no-active', '--quiet', 'python', '-c', 'import sys; print(sys.version_info[:2])'], { cwd: join(workspace.root, 'proj/library'), encoding: 'utf-8' }));
    const before = [picked(), await workspace.hashed({ graph: await workspace.graph(python), project: 'library', target: 'check--python' })];

    const graph = await workspace.write({ 'proj/library/.python-version': '3.14\n' }).graph(python);

    expect([picked(), await workspace.hashed({ graph, project: 'library', target: 'check--python' })]).toStrictEqual(before);
});

test.for([
    { file: 'mypy.ini in the member folder', project: 'library', target: 'check--python', files: { 'proj/library/src/library/__init__.py': 'def one():\n    return 1\n' }, added: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
    { file: 'ty.toml at the uv root', project: 'uv-tutorial', target: 'check--python', files: { '.ignore': 'proj/library/src/library/generated.py\n', 'proj/library/src/library/generated.py': 'def decoded() -> int:\n    return "invalid"\n' }, added: { 'ty.toml': '[src]\nrespect-ignore-files = false\n' } },
])('hashes apart and fails $project:$target of a graph built before $file appears', async ({ project, target, files, added }, { workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy', 'ty'] }), ...member('proj/library', {}, ONE), ...files });
    const task = { graph: await workspace.graph(python), project, target };
    const before = await workspace.hashed(task);

    await expect(workspace.execute(runCommands, task)).resolves.toMatchObject({ success: true });

    await workspace.write(added).graph(python);

    await expect(workspace.hashed(task)).resolves.not.toBe(before);
    await expect(workspace.execute(runCommands, task)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
});

test('hashes the check of the uv workspace typeCheckFiles names apart after an edit to the shared source', async ({ workspace, lock, root }) => {
    lock({ ...Record.mapKeys(root({ dev: ['ty'] }), (file) => posix.join('host', file)), 'shared/plugin.py': 'value: int = 1\n' }, 'host');
    const options = { typeCheckFiles: { host: ['shared/plugin.py'] } };
    const task = { project: 'uv-tutorial', target: 'check--python' };
    const before = await workspace.hashed({ graph: await workspace.graph(python, options), ...task });

    const graph = await workspace.write({ 'shared/plugin.py': 'value: int = 2\n' }).graph(python, options);

    await expect(workspace.hashed({ graph, ...task })).resolves.not.toBe(before);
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
    const hashes = await Array.fromAsync(Record.toEntries(edits), async ([file, changed]) => {
        const content = readFileSync(join(workspace.root, file), 'utf-8');
        const updated = await workspace.write({ [file]: `${content}\n${changed}` }).graph(python);
        const changedHash = await workspace.hashed({ graph: updated, ...task });
        workspace.write({ [file]: content });
        return changedHash;
    });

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
        return Promise.all(['library', 'application', 'words'].map((project) => workspace.hashed({ graph, project, target: 'check--python' })));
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
    const marked = await hashes();

    expect(nested).toStrictEqual(before);
    expect([...[documented, edited, relinked].map((after, index) => after.map((hash, project) => hash !== [before, documented, edited][index]?.[project])), marked[0] !== relinked[0]]).toStrictEqual([[true, true, false], [true, true, false], [true, true, false], true]);
});

test('hashes the check of a uv root apart after a source edit in its nested member, and not after a README edit there', async ({ workspace, write, lock, member }) => {
    lock(
        {
            'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*", "!{projectRoot}/README.md"] } }',
            'nested/owner/pyproject.toml': { project: { name: 'owner', version: '0.1.0', 'requires-python': '>=3.13' }, 'dependency-groups': { dev: ['ty'] }, tool: { uv: { workspace: { members: ['child'] } } } },
            ...member('nested/owner/child', {}, 'VALUE = 1\n'),
            'nested/owner/child/README.md': '# child\n',
        },
        'nested/owner',
    );
    const hashed = async () => workspace.hashed({ graph: await workspace.graph(python), project: 'owner', target: 'check--python' });
    const before = await hashed();

    write({ 'nested/owner/child/README.md': '# updated\n' });
    const documented = await hashed();
    write({ 'nested/owner/child/src/child/__init__.py': 'VALUE = 2\n' });
    const edited = await hashed();

    expect([documented === before, edited === before]).toStrictEqual([true, false]);
});

test('keeps the test hash of a member after an edit inside a uv workspace nested in its folder', async ({ workspace, write, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy', 'vulture', 'pytest>=8'] }), ...member('proj/library', {}, ONE), ...TESTED });
    lock({ ...member('proj/library/foreign', { tool: { uv: { workspace: { members: [] } } } }, 'X = 1\n') }, 'proj/library/foreign');
    const hashed = async () => {
        const graph = await workspace.graph(python);
        return workspace.hashed({ graph, project: 'library', target: 'test' });
    };
    const before = await hashed();

    write({ 'proj/library/foreign/src/foreign/__init__.py': 'X = 2\n' });

    await expect(hashed()).resolves.toStrictEqual(before);
});
