import { mkdirSync, readFileSync, symlinkSync } from 'node:fs';
import { join, posix } from 'node:path';
import { runCommandsExecutor } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import { runExecutor } from '@rasm/nx-python/executors/run/executor';
import { cleanExecutor } from '@rasm/nx/executors/clean/executor';
import { Record, Schema } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const EXITED = { errors: [{ reason: { _tag: 'Exited', code: 1 } }] };
const FAILED = { success: false };
const PASSED = { success: true };

const ENVIRONMENTS = { environmentPath: 'tmp/environments/{projectName}' };
const ONE = 'def one() -> int:\n    return 1\n';
const SOURCED = { tool: { uv: { sources: { library: { workspace: true } } } } };
const TESTED = { 'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n' };
const VERSIONED = 'from packaging.version import Version\n\n\ndef parsed(text: str) -> Version:\n    return Version(text)\n';

const suite = (name: string, source: string) => ({ [`proj/${name}/pyproject.toml`]: { project: { name, version: '0.1.0', 'requires-python': '>=3.13' } }, [`proj/${name}/conftest.py`]: source });

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CHECKS]

test.concurrent('keeps the checker and test environments of a member apart under a nested uv root', async ({ workspace, lock, root, member }) => {
    const folder = 'nested';
    lock({ ...Record.mapKeys({ ...root({ dev: ['mypy'], test: ['pytest>=8'] }), ...member('proj/library', {}, ONE), ...TESTED }, (file) => posix.join(folder, file)), 'pytest.toml': '[pytest]\n' }, folder);
    vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
    const graph = await workspace.graph(python, ENVIRONMENTS);

    await expect(workspace.execute(runExecutor, { graph, project: 'library', target: 'check' })).resolves.toMatchObject(PASSED);
    await expect(workspace.execute(runExecutor, { graph, project: 'library', target: 'test' })).resolves.toMatchObject(PASSED);
    expect(
        workspace
            .files('.venv')
            .values()
            .filter((file) => file.startsWith('tmp/environments/library/') && file.endsWith('/pyvenv.cfg'))
            .toArray(),
    ).toHaveLength(2);
});

test.concurrent('fails the check of a member importing a package only a sibling declares', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy'] }), ...member('proj/declaring', { project: { dependencies: ['packaging'] } }, VERSIONED), ...member('proj/importing', {}, VERSIONED) });
    const graph = await workspace.graph(python);

    await expect(workspace.execute(runExecutor, { graph, project: 'declaring', target: 'check' })).resolves.toMatchObject(PASSED);
    await expect(workspace.execute(runExecutor, { graph, project: 'importing', target: 'check' })).resolves.toMatchObject(FAILED);
});

test.concurrent.for([
    { case: 'a nested uv root that is its own only member with mypy and ty', folder: 'solo', nested: true, table: { project: { name: 'library' }, 'dependency-groups': { dev: ['mypy', 'ty'] } } },
    { case: 'a member whose optional dependencies alone hold mypy', folder: '.', nested: false, table: { project: { 'optional-dependencies': { lint: ['mypy'] } } } },
])('checks $case under one check target', async ({ folder, nested, table }, { workspace, lock, root, member }) => {
    lock({ ...(!nested && root()), ...member(nested ? folder : 'proj/library', table, ONE) }, folder);
    const graph = await workspace.graph(python, ENVIRONMENTS);

    await expect(workspace.execute(runExecutor, { graph, project: 'library', target: 'check' })).resolves.toMatchObject(PASSED);
});

test.concurrent('checks a workspace ty alone reads under its root, installing the members and the group naming ty and no other default group', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['ty'], test: ['iniconfig'] }, { uv: { 'default-groups': 'all' } }), ...member('proj/library', {}, ONE) });
    const graph = await workspace.graph(python, ENVIRONMENTS);

    await expect(workspace.execute(runExecutor, { graph, project: 'uv-tutorial', target: 'check' })).resolves.toMatchObject(PASSED);

    const installed = new Set(
        workspace
            .files('.venv')
            .values()
            .filter((file) => /^tmp\/environments\/uv-tutorial\/[^\/]+\/[^\/]+\/[^\/]+\/.*\.dist-info\/METADATA$/v.test(file))
            .map((file) => posix.basename(posix.dirname(file)).replace(/-[^\-]+\.dist-info$/v, '')),
    );

    expect([installed.has('ty'), installed.has('iniconfig'), 'check' in (graph.nodes['library']?.data.targets ?? {})]).toStrictEqual([true, false, false]);
});

test.concurrent('reads a linked member under the name others import it by, prints its own folder, and finds the one dependency it does not declare', async ({ workspace, lock, root, member }) => {
    const link = 'links/names/library';
    const source = 'proj/library/src/library';
    lock({
        ...root({ dev: ['ty', 'packaging'] }, { tool: { ty: { 'project-manager': { project: 'uv' }, environment: { 'extra-paths': ['links'] }, rules: { all: 'error' } } } }),
        ...member('proj/library', { project: { dependencies: ['iniconfig'] }, tool: { hatch: { build: { 'dev-mode-dirs': ['../../links'] } } } }),
        [`${source}/records.py`]: 'from typing import TYPE_CHECKING\n\nfrom iniconfig import IniConfig\n\nif TYPE_CHECKING:\n    from names.library.src.library.graphs import Inputs\n\n\nclass Record:\n    config: IniConfig\n\n    def graph(self, inputs: "Inputs") -> int:\n        return inputs.size\n',
        [`${source}/graphs.py`]: 'from names.library.src.library.records import Record\nfrom packaging.version import Version\n\n\nclass Inputs:\n    size: int = 1\n\n\ndef graphed(record: Record) -> int:\n    return record.graph(Inputs())\n\n\nwrong: int = Version("1").public\n',
    });
    mkdirSync(join(workspace.root, posix.dirname(link)), { recursive: true });
    symlinkSync(join(workspace.root, 'proj/library'), join(workspace.root, link), 'junction');
    const graph = await workspace.graph(python);
    const { result } = await workspace.execute(runExecutor, { graph, project: 'uv-tutorial', target: 'check' });

    expect([...new Set(result.terminalOutput.matchAll(/error\[(?<rule>[^\]]+)\].*?--> (?<file>[^:]+):/gsv).map(({ groups }) => `${groups?.['rule']} ${groups?.['file']}`))].toSorted()).toStrictEqual([`invalid-assignment ${source}/graphs.py`, `missing-direct-dependency ${source}/graphs.py`]);
});

test.concurrent.for([
    { file: 'a member source holding a type error ty finds from the root', folder: '.', groups: { dev: ['ty'] }, tool: {}, options: {}, project: 'uv-tutorial', initialFiles: {}, edit: { 'proj/library/src/library/result.py': 'def label() -> str:\n    return 12\n' } },
    { file: 'a shared source typeCheckFiles names', folder: 'host', groups: { dev: ['ty'] }, tool: {}, options: { typeCheckFiles: { host: ['shared/plugin.py'] } }, project: 'uv-tutorial', initialFiles: { 'shared/plugin.py': 'value: int = 1\n' }, edit: { 'shared/plugin.py': 'value: int = None\n' } },
    {
        file: 'ty.toml at the uv root',
        folder: '.',
        groups: { dev: ['ty'] },
        tool: {},
        options: {},
        project: 'uv-tutorial',
        initialFiles: { '.ignore': 'proj/library/src/library/generated.py\n', 'proj/library/src/library/generated.py': 'def decoded() -> int:\n    return "invalid"\n' },
        edit: { 'ty.toml': '[src]\nrespect-ignore-files = false\n' },
    },
    { file: 'mypy.ini in the member folder', folder: '.', groups: { dev: ['mypy'] }, tool: {}, options: {}, project: 'library', initialFiles: { 'proj/library/src/library/__init__.py': 'def one():\n    return 1\n' }, edit: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
    {
        file: 'a source Refurb reads beside one the mypy arguments of the manifest exclude',
        folder: '.',
        groups: { dev: ['refurb'] },
        tool: { refurb: { mypy_args: ['--exclude', 'generated[.]py$'] } },
        options: {},
        project: 'library',
        initialFiles: { 'proj/library/src/library/generated.py': 'def incomplete(\n' },
        edit: { 'proj/library/src/library/handwritten.py': 'def incomplete(\n' },
    },
])('passes, then fails under another hash after an edit to $file', async ({ folder, groups, tool, options, project, initialFiles, edit }, { workspace, write, lock, root, member }) => {
    lock({ ...Record.mapKeys({ ...root(groups, { tool }), ...member('proj/library', {}, ONE) }, (file) => posix.join(folder, file)), ...initialFiles }, folder);
    const checked = async () => {
        const task = { graph: await workspace.graph(python, options), project, target: 'check' };
        const [hash, { success }] = [await workspace.hashed(task), await workspace.execute(runExecutor, task)];
        return { hash, success };
    };
    const before = await checked();

    write(edit);
    const after = await checked();

    expect([before.success, after.success, before.hash === after.hash]).toStrictEqual([true, false, false]);
});

test.concurrent.for([
    { checker: 'mypy', settings: { mypy: { disable_error_code: ['import-not-found'], strict: true } }, defect: 'def broken():\n    return 1\n' },
    { checker: 'refurb', settings: {}, defect: 'def broken() -> None:\n    print("")\n' },
])('checks two members in one $checker process and gives each its own findings', async ({ checker, settings, defect }, { workspace, lock, root }) => {
    lock({ ...root({ dev: [checker] }, { tool: settings }), ...suite('first', ONE), ...suite('second', defect) });
    const starts = posix.join(workspace.root, 'uv.txt');
    workspace.commands({ uv: `case "$1" in run) echo "$*" >> '${starts}' ;; esac\nPATH="\${PATH#*:}" exec uv "$@"` }, { folder: posix.join('tmp', 'uv') });
    const graph = await workspace.graph(python, ENVIRONMENTS);

    const results = await workspace.batch(runExecutor, { graph, projects: ['first', 'second'], target: `check--${checker}` });
    const finding: unknown = expect.stringMatching(/^proj\/second\/conftest\.py:\d+/v);

    expect(results).toMatchObject({ [`first:check--${checker}`]: { success: true, terminalOutput: '' }, [`second:check--${checker}`]: { success: false, terminalOutput: finding } });
    expect(readFileSync(starts, 'utf-8').trim().split('\n')).toHaveLength(1);
});

test.concurrent('leaves the other members of a batch unproven once a syntax error stops their process', async ({ workspace, lock, root }) => {
    lock({ ...root({ dev: ['refurb'] }), ...suite('first', ONE), ...suite('second', 'def incomplete(\n') });
    const graph = await workspace.graph(python, ENVIRONMENTS);

    await expect(workspace.batch(runExecutor, { graph, projects: ['first', 'second'], target: 'check--refurb' })).resolves.toMatchObject({ 'first:check--refurb': { success: false, status: 'skipped' }, 'second:check--refurb': { success: false } });
});

test.concurrent('passes mypy the lowest Python minor each requires-python range admits', async ({ workspace, lock, root, member }) => {
    const floors = { '>=3.13': '3.13', '==3.13.*': '3.13', '~=3.13.1': '3.13', '>3.12': '3.12', '>=3.13,<3.16': '3.13', '!=3.14,>=3.13': '3.13' };
    const names = Record.keys(floors).map((range, index) => [`member-${index}`, range] as const);
    lock({ ...root({ dev: ['mypy'] }), ...Record.fromEntries(names.flatMap(([name, range]) => Record.toEntries(member(`proj/${name}`, { project: { 'requires-python': range } })))) });
    const graph = await workspace.graph(python);

    const passed = await Promise.all(
        names.map(async ([project, range]) => {
            const { command } = await workspace.targetOptions(Schema.Struct({ command: Schema.Array(Schema.String) }), { graph, project, target: 'check' });
            return [range, command[command.indexOf('--python-version') + 1]] as const;
        }),
    );

    expect(Record.fromEntries(passed)).toStrictEqual(floors);
});

// --- [PYTEST]

test.concurrent('infers the test target of a member with its first test file and drops it with its last', async ({ workspace, write, lock, root, member }) => {
    lock({ ...root({ test: ['pytest>=8'] }), ...member('proj/library', {}, ONE) });
    const empty = await workspace.graph(python);
    const populated = await write(TESTED).graph(python);
    const removed = await write(Record.map(TESTED, () => null)).graph(python);

    expect([empty, populated, removed].map((graph) => 'test' in (graph.nodes['library']?.data.targets ?? {}))).toStrictEqual([false, true, false]);
});

test.concurrent.for([
    { groups: 'the test group installs a workspace member bringing pytest', dev: [], testing: ['helper'], source: TESTED['proj/library/tests/test_library.py'] },
    { groups: 'an earlier group installs the member and the test group names pytest', dev: ['helper'], testing: ['pytest>=8', 'typing-extensions'], source: 'from typing_extensions import TypeAliasType\n\n\ndef test_type_alias() -> None:\n    assert TypeAliasType("Item", int).__value__ is int\n' },
])('runs pytest in the environment of the selected groups when $groups', async ({ dev, testing, source }, { workspace, lock, root, member }) => {
    lock({ ...root({ dev, test: testing }, { sources: ['helper'] }), ...member('proj/library', {}, ONE), 'proj/library/tests/test_library.py': source, 'proj/helper/pyproject.toml': { project: { name: 'helper', version: '0.1.0', 'requires-python': '>=3.13', dependencies: ['pytest>=8'] } } });
    const graph = await workspace.graph(python);
    const report = posix.join(workspace.root, 'pytest.xml');

    await expect(workspace.execute(runExecutor, { graph, project: 'library', target: 'test' }, { __unparsed__: [`--junitxml=${report}`] })).resolves.toMatchObject(PASSED);
    expect(readFileSync(report, 'utf-8')).toContain('tests="1"');
});

test.concurrent('refuses member tests and the root check once a sibling manifest leaves the lock stale', async ({ workspace, write, lock, root, member }) => {
    lock({ ...root({ test: ['pytest>=8'] }), ...member('proj/library', {}, ONE), ...member('proj/application', { project: { dependencies: ['library'] }, ...SOURCED }), ...TESTED });

    const graph = await write(member('proj/application', { project: { dependencies: ['library', 'packaging'] }, ...SOURCED })).graph(python);

    await expect(workspace.execute(runExecutor, { graph, project: 'library', target: 'test' })).resolves.toMatchObject(FAILED);
    await expect(workspace.execute(runExecutor, { graph, project: 'uv-tutorial', target: 'check' })).rejects.toMatchObject(EXITED);
});

test.concurrent.for([
    { manifests: 'configured', options: { hostedManifests: ['host_manifest.toml'] }, tested: { library: ['test'], hosted: [], 'host-harness': ['test-host'], 'host-suite': [] } },
    { manifests: 'unconfigured', options: {}, tested: { library: ['test'], hosted: ['test'], 'host-harness': ['test'], 'host-suite': ['test'] } },
])('withholds pytest from members holding a host manifest at their root and from suites depending on one, and runs that of their harness as a host suite, with hostedManifests $manifests', async ({ options, tested }, { workspace, lock, root, member }) => {
    lock({
        ...root({ dev: ['mypy'], test: ['pytest>=9'] }, { sources: ['host-harness'] }),
        ...member('proj/library', {}, ONE),
        ...TESTED,
        'proj/hosted/pyproject.toml': { project: { name: 'hosted', version: '0.1.0' } },
        'proj/hosted/host_manifest.toml': 'id = "hosted"\nversion = "0.1.0"\n',
        'proj/hosted/test_hosted.py': 'def test_hosted() -> None:\n    assert True\n',
        'proj/host-suite/pyproject.toml': { project: { name: 'host-suite', version: '0.1.0', dependencies: ['host-harness'] }, tool: { uv: { sources: { 'host-harness': { workspace: true } } } } },
        'proj/host-suite/test_host.py': 'def test_host() -> None:\n    assert True\n',
        ...member('proj/host-harness', { project: { scripts: { 'host-pytest': 'host_harness:main' } } }, 'def main() -> None:\n    pass\n'),
        'proj/host-harness/probe/host_manifest.toml': 'id = "probe"\nversion = "0.1.0"\n',
        'proj/host-harness/test_support.py': 'def test_support() -> None:\n    assert True\n',
    });

    const graph = await workspace.graph(python, options);

    expect(Record.map(tested, (_, name) => ['test', 'test-host'].filter((target) => target in (graph.nodes[name]?.data.targets ?? {})))).toStrictEqual(tested);
    expect(graph.nodes['hosted']?.data.targets).toHaveProperty('check');
});

test.concurrent.for([
    { file: 'an empty pytest.toml', memberFiles: { 'proj/library/pytest.toml': '' }, tested: true },
    { file: 'no pytest file', memberFiles: {}, tested: false },
])('infers a test target for a member whose tests match only the pytest default patterns under a root whose python_files match none, given $file in the member', async ({ memberFiles, tested }, { workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['pytest>=8'] }, { tool: { pytest: { ini_options: { python_files: ['check_*.py'] } } } }), ...member('proj/library', {}, ONE), ...TESTED, ...memberFiles });

    const graph = await workspace.graph(python);

    expect('test' in (graph.nodes['library']?.data.targets ?? {})).toBe(tested);
});

// --- [BUILD]

test.concurrent.for([
    { output: 'no plugin options', options: {}, folder: 'dist', uv: {} },
    { output: 'outputPath', options: { outputPath: '.artifacts/uv/{projectName}' }, folder: '.artifacts/uv/my-lib', uv: {} },
    { output: 'the member installed as a wheel', options: {}, folder: 'dist', uv: { sources: { 'my-lib': { workspace: true, editable: false } } } },
])('writes the sdist and wheel of a member to the outputs its build declares, with $output', async ({ options, folder, uv }, { workspace, lock, member }) => {
    lock({ 'pyproject.toml': { tool: { uv: { ...uv, workspace: { members: ['proj/*'] } } } }, ...member('proj/my-lib', { project: { readme: 'README.md' } }, ONE), 'proj/my-lib/README.md': '# my-lib\n' });
    const graph = await workspace.graph(python, options);
    const task = { graph, project: 'my-lib', target: 'build' };
    const before = workspace.files('tmp');

    await expect(workspace.execute(runCommandsExecutor, task)).resolves.toMatchObject(PASSED);

    const builtFiles = workspace.files('tmp').difference(before);

    expect([[...builtFiles.difference(workspace.cached(task))], [...builtFiles].filter((file) => /\.(?:whl|tar\.gz)$/v.test(file)).toSorted()]).toStrictEqual([[], [posix.join(folder, 'my_lib-0.1.0-py3-none-any.whl'), posix.join(folder, 'my_lib-0.1.0.tar.gz')]]);
});

// --- [CLEAN]

test.concurrent('removes the environments, bytecode, and tool caches of a member under clean -c cache alone, keeping those of its siblings', async ({ workspace, lock, root, member }) => {
    lock({ ...root({ dev: ['mypy'], test: ['pytest>=8'] }), ...member('proj/library', {}, ONE), ...member('proj/application', { project: { dependencies: ['library'] }, ...SOURCED }), ...TESTED });
    workspace.committed();
    vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
    vi.stubEnv('PYTHONPYCACHEPREFIX', undefined);
    const graph = await workspace.graph(python, { environmentPath: '.cache/uv/envs' });
    const caches = () => new Set([...workspace.files()].filter((file) => file.startsWith('.cache/') || (file.startsWith('proj/library/') && file.includes('/__pycache__/'))));
    await workspace.execute(runExecutor, { graph, project: 'application', target: 'check' });
    const sibling = caches();
    await workspace.execute(runExecutor, { graph, project: 'library', target: 'check' });
    await workspace.execute(runExecutor, { graph, project: 'library', target: 'test' });
    const cacheFiles = caches().difference(sibling);

    await workspace.execute(cleanExecutor, { graph, project: 'library', target: 'clean' });
    const plain = caches();
    await workspace.execute(cleanExecutor, { graph, project: 'library', target: 'clean', configuration: 'cache' });

    expect({
        environments: [...cacheFiles].filter((file) => file.endsWith('/pyvenv.cfg')).length,
        bytecode: [...cacheFiles].some((file) => file.startsWith('proj/library/')),
        tools: ['mypy', 'pytest'].filter((tool) => [...cacheFiles].some((file) => file.startsWith(`.cache/${tool}/`))),
        keptByPlainClean: cacheFiles.isSubsetOf(plain),
        leftByCacheClean: [...caches().symmetricDifference(sibling)],
    }).toStrictEqual({ environments: 2, bytecode: true, tools: ['pytest'], keptByPlainClean: true, leftByCacheClean: [] });
});
