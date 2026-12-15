import { execFileSync } from 'node:child_process';
import { symlinkSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import python from '@rasm/nx-python';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Predicate, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = {
    'proj/words/pyproject.toml': `[project]\nname = "words"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'proj/words/src/words/__init__.py': 'WORD = "one"\n',
};
const HELPER = {
    'proj/helper/pyproject.toml': `[project]\nname = "helper"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["words"]\n\n[tool.uv.sources]\nwords = { workspace = true }\n${uv.built}`,
    'proj/helper/src/helper/__init__.py': 'from words import WORD\n',
};
const CHECKS = {
    'proj/checks/pyproject.toml': `[project]\nname = "checks"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[project.entry-points."refurb.plugins"]\nchecks = "checks"\n${uv.built}`,
    'proj/checks/src/checks/__init__.py': 'NAME = "checks"\n',
};
const STUBS = {
    'proj/words-stubs/pyproject.toml': `[project]\nname = "words-stubs"\nversion = "0.1.0"\nrequires-python = ">=3.13"\nclassifiers = ["Typing :: Stubs Only"]\n${uv.built}`,
    'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: str\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const BatchedCommands = Schema.Struct({
    commands: Schema.Array(Schema.Struct({ command: Schema.Array(Schema.String) })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('python task hashing', () => {
    test('ignores the ambient python when uv selects an explicit interpreter', async ({ workspace }) => {
        uv.lock(workspace, uv.workspace(['mypy']));
        vi.stubEnv('UV_PYTHON', execFileSync(...workspace.spawned('uv', ['python', 'find', '--system'], { encoding: 'utf-8' })).trim());
        const task = { graph: await workspace.graph(python), project: 'library', target: 'check' };
        const before = await workspace.hashed(task);

        Workspace.prependPath(join(workspace.root, 'tmp', 'bin'), { python: 'exit 1' });

        await expect(workspace.hashed(task)).resolves.toBe(before);
    });

    test('changes the hash of check, check--python, and build after .python-version appears at the uv root', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy']), ...uv.application });
        const tasks = [
            { project: 'application', target: 'check' },
            { project: 'uv-tutorial', target: 'check--python' },
            { project: 'application', target: 'build' },
        ];
        const graph = await workspace.graph(python);
        const before = await Promise.all(tasks.map(({ project, target }) => workspace.hashed({ graph, project, target })));

        const edited = await workspace.write({ '.python-version': '3.13\n' }).graph(python);
        const after = await Promise.all(tasks.map(({ project, target }) => workspace.hashed({ graph: edited, project, target })));

        expect(
            Iterator.zip([after, before])
                .map(([next, prev]) => next === prev)
                .toArray(),
        ).toStrictEqual([false, false, false]);
    });

    test('keeps the check hash of a member after a .python-version in the member root, whose minor uv run never picks', async ({ workspace }) => {
        uv.lock(workspace, uv.workspace(['mypy']));
        const picked = () => execFileSync(...workspace.spawned('uv', ['run', '--no-active', '--quiet', 'python', '-c', 'import sys; print(sys.version_info[:2])'], { cwd: join(workspace.root, 'proj/library'), encoding: 'utf-8' }));
        const before = await workspace.hashed({ graph: await workspace.graph(python), project: 'library', target: 'check' });
        const interpreter = picked();

        const after = await workspace.hashed({ graph: await workspace.write({ 'proj/library/.python-version': '3.14\n' }).graph(python), project: 'library', target: 'check' });

        expect([picked(), after]).toStrictEqual([interpreter, before]);
    });

    test.for([
        { case: 'mypy.ini appears in folder refurb builds mypy from', project: 'library', target: 'check', files: uv.workspace(['refurb']), edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
        {
            case: 'edit to member manifest, which ty reads through uv and no createNodes pattern matches',
            project: 'uv-tutorial',
            target: 'check--python',
            files: uv.workspace(['ty']),
            edited: { 'proj/library/pyproject.toml': `${uv.library['proj/library/pyproject.toml']}\n[project.urls]\nSource = "https://example.invalid"\n` },
        },
        { case: 'edit to dependency of workspace member its dependency group installs', project: 'library', target: 'test', files: { ...uv.workspace(['pytest>=8', 'helper'], ['helper']), ...WORDS, ...HELPER, ...uv.tested }, edited: { 'proj/words/src/words/__init__.py': 'WORD = "two"\n' } },
    ])('changes hash of $project:$target after $case', async ({ project, target, files, edited }, { workspace }) => {
        uv.lock(workspace, files);
        const before = await workspace.hashed({ graph: await workspace.graph(python), project, target });

        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(python), project, target });

        expect(after).not.toBe(before);
    });

    test.for([
        {
            case: 'refurb plugin is ignored by mypy-only check and hashed by refurb check',
            dev: ['mypy', 'checks'],
            edited: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' },
            changes: false,
        },
        {
            case: 'refurb plugin is hashed when refurb runs in check',
            dev: ['refurb', 'checks'],
            edited: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' },
            changes: true,
        },
    ])('applies <tool>.plugins entry-point filter: $case', async ({ dev, edited, changes }, { workspace }) => {
        uv.lock(workspace, { ...uv.workspace(dev, ['checks']), ...CHECKS });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'check' });

        const edits = await workspace.write(edited).graph(python);
        const after = await workspace.hashed({ graph: edits, project: 'library', target: 'check' });

        expect(after !== before).toBe(changes);
    });

    test('passes mypy the lowest Python minor the requires-python range of each member admits, as packaging.specifiers works it', async ({ workspace }) => {
        const ranges = { floored: '>=3.13', wildcard: '==3.13.*', compatible: '~=3.13.1', above: '>3.12', bounded: '>=3.13,<3.16', excluding: '!=3.14,>=3.13' };
        const members = Record.toEntries(ranges).flatMap(([name, range]): readonly (readonly [string, string])[] => [
            [`proj/${name}/pyproject.toml`, `[project]\nname = "${name}"\nversion = "0.1.0"\nrequires-python = "${range}"\n${uv.built}`],
            [`proj/${name}/src/${name}/__init__.py`, ''],
        ]);
        uv.lock(workspace, { ...uv.workspace(['mypy']), ...Record.fromEntries(members) });

        const graph = await workspace.graph(python);

        const options = await Promise.all(Record.keys(ranges).map((name) => Workspace.targetOptions(BatchedCommands, { graph, project: name, target: 'check' })));
        const floors = Iterator.zip([Record.keys(ranges), options])
            .map(([name, { commands }]) => {
                const words = commands[0]?.command ?? [];
                const index = words.indexOf('--python-version');
                return [name, index === -1 ? undefined : words[index + 1]] as const;
            })
            .toArray();

        expect(Record.fromEntries(floors)).toStrictEqual({ floored: '3.13', wildcard: '3.13', compatible: '3.13', above: '3.12', bounded: '3.13', excluding: '3.13' });
    });

    test.for([
        {
            case: 'mypy.ini in member root',
            project: 'library',
            target: 'check',
            files: { 'proj/library/src/library/__init__.py': 'def one():\n    return 1\n' },
            edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' },
        },
        {
            case: 'ty.toml at uv root',
            project: 'uv-tutorial',
            target: 'check--python',
            files: { '.ignore': 'proj/library/src/library/generated.py\n', 'proj/library/src/library/generated.py': 'def decoded() -> int:\n    return "invalid"\n' },
            edited: { 'ty.toml': '[src]\nrespect-ignore-files = false\n' },
        },
    ])('changes $target hash and result of $project in graph built before $case', async ({ project, target, files, edited }, { workspace, check }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy', 'ty']), ...files });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project, target });
        const passed = await check({ graph, project, target });

        await workspace.write(edited).graph(python);

        const after = await workspace.hashed({ graph, project, target });
        const failed = await check({ graph, project, target });

        expect([passed, failed, after === before]).toStrictEqual([true, false, false]);
    });

    test.for([
        ['PYTEST_ADDOPTS', '-k smoke'],
        ['UV_PYTHON_PREFERENCE', 'only-managed'],
    ] as const)('changes the pytest hash of a member once %s changes', async ([name, value], { workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['pytest>=8']), ...uv.tested });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'test' });
        vi.stubEnv(name, value);

        const after = await workspace.hashed({ graph, project: 'library', target: 'test' });

        expect(after).not.toBe(before);
    });

    test('changes the pytest hash of a member in the graph built before a conftest.py in a folder above it', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['pytest>=8']), ...uv.tested });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'test' });

        await workspace.write({ 'proj/conftest.py': '' }).graph(python);

        const after = await workspace.hashed({ graph, project: 'library', target: 'test' });

        expect(after).not.toBe(before);
    });

    test('hashes PEP 561 markers and editable links in-process without runtime link scripts', async ({ workspace }) => {
        uv.lock(workspace, {
            ...uv.workspace(['mypy']),
            ...uv.application,
            ...WORDS,
            'proj/library/pyproject.toml': `${uv.library['proj/library/pyproject.toml']}\n[tool.hatch.build]\ndev-mode-dirs = ["../../editable paths"]\n`,
            'sources/first/__init__.py': 'VALUE = 1\n',
            'sources/first/README.md': '# first\n',
            'sources/second/__init__.py': 'VALUE = 2\n',
            'editable paths/.gitkeep': '',
        });
        const link = join(workspace.root, 'editable paths/library');
        symlinkSync(join(workspace.root, 'sources/first'), link, 'junction');
        const graph = await workspace.graph(python);
        const hashes = (held: typeof graph) => Promise.all(['library', 'application', 'words'].map((project) => workspace.hashed({ graph: held, project, target: 'check' })));
        const before = await hashes(graph);
        const inputs = graph.nodes['library']?.data.targets?.['check']?.inputs ?? [];

        expect(inputs).toContain('{workspaceRoot}/editable paths/**/*');
        expect(inputs).toContain('!{workspaceRoot}/editable paths/**/*.md');
        expect(inputs).toContain('{workspaceRoot}/sources/first/**/*');
        expect(inputs).toContain('!{workspaceRoot}/sources/first/**/*.md');
        expect(inputs.some((input) => Predicate.hasProperty(input, 'runtime') && Predicate.isString(input.runtime) && input.runtime.includes('links'))).toBe(false);

        symlinkSync(join(workspace.root, 'sources/second'), join(workspace.root, 'sources/first/nested'), 'junction');
        const nested = await hashes(await workspace.graph(python));

        expect(nested).toStrictEqual(before);

        await workspace.write({ 'sources/first/README.md': '# updated\n' }).graph(python);
        const afterReadme = await hashes(graph);

        expect(afterReadme).toStrictEqual(before);

        await workspace.write({ 'sources/first/__init__.py': 'VALUE = 3\n' }).graph(python);
        const editedSource = await hashes(graph);

        expect(editedSource.map((hash, index) => hash !== before[index])).toStrictEqual([true, true, false]);

        unlinkSync(link);
        symlinkSync(join(workspace.root, 'sources/second'), link, 'junction');
        const relinkedGraph = await workspace.write({ 'editable paths/.relinked': '' }).graph(python);
        const relinkedInputs = relinkedGraph.nodes['library']?.data.targets?.['check']?.inputs ?? [];
        const relinked = await hashes(relinkedGraph);
        const marked = await hashes(await workspace.write({ 'proj/library/src/library/py.typed': '' }).graph(python));

        expect(relinkedInputs).toContain('{workspaceRoot}/sources/second/**/*');
        expect(relinkedInputs).not.toContain('{workspaceRoot}/sources/first/**/*');
        expect(relinked.map((hash, index) => hash !== editedSource[index])).toStrictEqual([true, true, false]);
        expect(marked[0]).not.toBe(relinked[0]);
    });

    test('excludes nested own members from parent ty raw fileset globs while tracking them through project-scoped inputs', async ({ workspace }) => {
        uv.lock(
            workspace,
            {
                'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*","!{projectRoot}/README.md"]}}',
                'nested/owner/pyproject.toml': '[project]\nname = "owner"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ["ty"]\n\n[tool.uv.workspace]\nmembers = ["child"]\n',
                'nested/owner/child/pyproject.toml': `[project]\nname = "child"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
                'nested/owner/child/src/child/__init__.py': 'VALUE = 1\n',
                'nested/owner/child/README.md': '# child\n',
            },
            'nested/owner',
        );
        const graph = await workspace.graph(python);
        const inputs = graph.nodes['owner']?.data.targets?.['check']?.inputs ?? [];
        const before = await workspace.hashed({ graph, project: 'owner', target: 'check' });

        const afterReadme = await workspace.hashed({ graph: await workspace.write({ 'nested/owner/child/README.md': '# updated\n' }).graph(python), project: 'owner', target: 'check' });
        const afterSource = await workspace.hashed({ graph: await workspace.write({ 'nested/owner/child/src/child/__init__.py': 'VALUE = 2\n' }).graph(python), project: 'owner', target: 'check' });

        expect(inputs).toContain('!{workspaceRoot}/nested/owner/child/**/*');
        expect(inputs).toContainEqual({ input: 'default', projects: ['child'] });
        expect(inputs).not.toContainEqual({ input: 'default', projects: [] });
        expect([afterReadme === before, afterSource === before]).toStrictEqual([true, false]);
    });

    test('excludes nested foreign uv workspaces from member mypy, vulture, and pytest inputs', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy', 'vulture', 'pytest>=8']), ...uv.tested });
        uv.lock(
            workspace,
            {
                'proj/library/foreign/pyproject.toml': '[project]\nname = "foreign"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[tool.uv.workspace]\nmembers = []\n',
                'proj/library/foreign/src/foreign/__init__.py': 'X = 1\n',
            },
            'proj/library/foreign',
        );
        const graph = await workspace.graph(python);
        const [beforeCheck, beforeTest] = await Promise.all([workspace.hashed({ graph, project: 'library', target: 'check' }), workspace.hashed({ graph, project: 'library', target: 'test' })]);

        const edited = await workspace.write({ 'proj/library/foreign/src/foreign/__init__.py': 'X = 2\n' }).graph(python);
        const [afterCheck, afterTest] = await Promise.all([workspace.hashed({ graph: edited, project: 'library', target: 'check' }), workspace.hashed({ graph: edited, project: 'library', target: 'test' })]);

        expect(graph.nodes['library']?.data.targets?.['check']?.inputs).toContain('!{workspaceRoot}/proj/library/foreign/**/*');
        expect(graph.nodes['library']?.data.targets?.['test']?.inputs).toContain('!{workspaceRoot}/proj/library/foreign/**/*');
        expect([afterCheck === beforeCheck, afterTest === beforeTest]).toStrictEqual([true, true]);
    });

    test('ignores Typing :: Stubs Only packages in pytest inputs while keeping them in mypy inputs', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy', 'pytest>=8', 'words-stubs'], ['words-stubs']), ...STUBS, ...uv.tested });
        const graph = await workspace.graph(python);
        const [beforeCheck, beforeTest] = await Promise.all([workspace.hashed({ graph, project: 'library', target: 'check' }), workspace.hashed({ graph, project: 'library', target: 'test' })]);

        const edited = await workspace.write({ 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: int\n' }).graph(python);
        const [afterCheck, afterTest] = await Promise.all([workspace.hashed({ graph: edited, project: 'library', target: 'check' }), workspace.hashed({ graph: edited, project: 'library', target: 'test' })]);

        expect([afterCheck !== beforeCheck, afterTest === beforeTest]).toStrictEqual([true, true]);
    });
});
