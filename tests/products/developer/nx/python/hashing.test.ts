import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import python from '@rasm/nx-python';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import * as fixtures from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = {
    'proj/words/pyproject.toml': `[project]\nname = "words"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${fixtures.BUILT}`,
    'proj/words/src/words/__init__.py': 'WORD = "one"\n',
};
const HELPER = {
    'proj/helper/pyproject.toml': `[project]\nname = "helper"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["words"]\n\n[tool.uv.sources]\nwords = { workspace = true }\n${fixtures.BUILT}`,
    'proj/helper/src/helper/__init__.py': 'from words import WORD\n',
};
const CHECKS = {
    'proj/checks/pyproject.toml': `[project]\nname = "checks"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[project.entry-points."refurb.plugins"]\nchecks = "checks"\n${fixtures.BUILT}`,
    'proj/checks/src/checks/__init__.py': 'NAME = "checks"\n',
};
const STUBS = {
    'proj/words-stubs/pyproject.toml': `[project]\nname = "words-stubs"\nversion = "0.1.0"\nrequires-python = ">=3.13"\nclassifiers = ["Typing :: Stubs Only"]\n${fixtures.BUILT}`,
    'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: str\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const BatchedCommands = Schema.Struct({
    commands: Schema.Array(Schema.Struct({ command: Schema.Array(Schema.String) })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = fixtures.it.extend('allTools', { scope: 'file' }, async ({ fileWorkspace }) => {
    fixtures.locked(fileWorkspace, { ...fixtures.workspacedUv(['mypy', 'refurb', 'ty', 'pytest>=8']), ...fixtures.TESTED });
    return { workspace: fileWorkspace, graph: await fileWorkspace.graph(python) };
});

describe('python task hashing', () => {
    it.for([
        { file: 'uv.toml', content: 'compile-bytecode = false\n' },
        { file: '.python-version', content: '3.13\n' },
        { file: '.python-versions', content: '3.13\n' },
    ])('changes the hash of check, check--python, and build after $file appears at the uv root', async ({ file, content }, { workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['mypy']), ...fixtures.APPLICATION });
        const tasks = [
            { project: 'application', target: 'check' },
            { project: 'uv-tutorial', target: 'check--python' },
            { project: 'application', target: 'build' },
        ];
        const graph = await workspace.graph(python);
        const before = await Promise.all(tasks.map(({ project, target }) => workspace.hashed({ graph, project, target })));

        const edited = await workspace.write({ [file]: content }).graph(python);
        const after = await Promise.all(tasks.map(({ project, target }) => workspace.hashed({ graph: edited, project, target })));

        expect(
            Iterator.zip([after, before])
                .map(([next, prev]) => next === prev)
                .toArray(),
        ).toStrictEqual([false, false, false]);
    });

    it('keeps the check hash of a member after a .python-version in the member root, whose minor uv run never picks', async ({ workspace }) => {
        fixtures.locked(workspace, fixtures.workspacedUv(['mypy']));
        const picked = () => execFileSync(...workspace.spawned('uv', ['run', '--no-active', '--quiet', 'python', '-c', 'import sys; print(sys.version_info[:2])'], { cwd: join(workspace.root, 'proj/library'), encoding: 'utf-8' }));
        const [before, interpreter] = [await workspace.hashed({ graph: await workspace.graph(python), project: 'library', target: 'check' }), picked()];

        const after = await workspace.hashed({ graph: await workspace.write({ 'proj/library/.python-version': '3.14\n' }).graph(python), project: 'library', target: 'check' });

        expect([picked(), after]).toStrictEqual([interpreter, before]);
    });

    it.for([
        { case: 'a mypy.ini appears in the folder refurb builds mypy from', project: 'library', target: 'check', files: fixtures.workspacedUv(['refurb']), edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
        {
            case: 'an edit to a member manifest, which ty reads through uv and no createNodes pattern matches',
            project: 'uv-tutorial',
            target: 'check--python',
            files: fixtures.workspacedUv(['ty']),
            edited: { 'proj/library/pyproject.toml': `${fixtures.LIBRARY['proj/library/pyproject.toml']}\n[project.urls]\nSource = "https://example.invalid"\n` },
        },
        { case: 'an edit to a dependency of a workspace member its dependency group installs', project: 'library', target: 'test', files: { ...fixtures.workspacedUv(['pytest>=8', 'helper'], ['helper']), ...WORDS, ...HELPER, ...fixtures.TESTED }, edited: { 'proj/words/src/words/__init__.py': 'WORD = "two"\n' } },
    ])('changes the hash of $project:$target after $case', async ({ project, target, files, edited }, { workspace }) => {
        fixtures.locked(workspace, files);
        const before = await workspace.hashed({ graph: await workspace.graph(python), project, target });

        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(python), project, target });

        expect(after).not.toBe(before);
    });

    it.for([
        {
            case: 'a refurb plugin is ignored by mypy-only check and hashed by refurb check',
            dev: ['mypy', 'checks', 'words-stubs'],
            edited: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' },
            changes: false,
        },
        {
            case: 'a refurb plugin is hashed when refurb runs in check',
            dev: ['refurb', 'checks', 'words-stubs'],
            edited: { 'proj/checks/src/checks/__init__.py': 'NAME = "renamed"\n' },
            changes: true,
        },
        {
            case: 'a stubs package is hashed by mypy check',
            dev: ['mypy', 'checks', 'words-stubs'],
            edited: { 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: int\n' },
            changes: true,
        },
    ])('applies the <tool>.plugins entry-point filter: $case', async ({ dev, edited, changes }, { workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(dev, ['checks', 'words-stubs']), ...CHECKS, ...STUBS });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'check' });

        const edits = await workspace.write(edited).graph(python);
        const after = await workspace.hashed({ graph: edits, project: 'library', target: 'check' });

        expect(after !== before).toBe(changes);
    });

    it('passes mypy the lowest Python minor the requires-python range of each member admits, as packaging.specifiers works it', async ({ workspace }) => {
        const ranges = { floored: '>=3.13', wildcard: '==3.13.*', compatible: '~=3.13.1', above: '>3.12', bounded: '>=3.13,<3.16', excluding: '!=3.14,>=3.13' };
        const members = Record.toEntries(ranges).flatMap(([name, range]): readonly (readonly [string, string])[] => [
            [`proj/${name}/pyproject.toml`, `[project]\nname = "${name}"\nversion = "0.1.0"\nrequires-python = "${range}"\n${fixtures.BUILT}`],
            [`proj/${name}/src/${name}/__init__.py`, ''],
        ]);
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['mypy']), ...Record.fromEntries(members) });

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

    it.for([
        { case: 'a mypy.ini in the member root', project: 'library', target: 'check', source: 'def one():\n    return 1\n', edited: { 'proj/library/mypy.ini': '[mypy]\ndisallow_untyped_defs = True\n' } },
        { case: 'a mypy table in the member manifest', project: 'library', target: 'check', source: 'def one():\n    return 1\n', edited: { 'proj/library/pyproject.toml': `${fixtures.LIBRARY['proj/library/pyproject.toml']}\n[tool.mypy]\ndisallow_untyped_defs = true\n` } },
        { case: 'a ty.toml at the uv root', project: 'uv-tutorial', target: 'check--python', source: 'def one() -> float:\n    return 1 / 0\n', edited: { 'ty.toml': '[rules]\ndivision-by-zero = "error"\n' } },
    ])('changes the $target hash and result of $project in the graph built before $case', async ({ project, target, source, edited }, { workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['mypy', 'ty']), 'proj/library/src/library/__init__.py': source });
        const graph = await workspace.graph(python);
        const [before, passed] = [await workspace.hashed({ graph, project, target }), await fixtures.runCheck(workspace, graph, project, target)];

        await workspace.write(edited).graph(python);

        const [after, failed] = [await workspace.hashed({ graph, project, target }), await fixtures.runCheck(workspace, graph, project, target)];

        expect([passed, failed, after === before]).toStrictEqual([true, false, false]);
    });

    it.for([
        { variable: 'PYTEST_ADDOPTS', value: '-k smoke', project: 'library', target: 'test' },
        { variable: 'MYPYPATH', value: 'stubs', project: 'library', target: 'check' },
        { variable: 'TY_CONFIG_FILE', value: 'other.toml', project: 'uv-tutorial', target: 'check--python' },
    ])('changes the hash of $project:$target once $variable is set', async ({ variable, value, project, target }, { allTools: { workspace, graph } }) => {
        const before = await workspace.hashed({ graph, project, target });
        vi.stubEnv(variable, value);

        const after = await workspace.hashed({ graph, project, target });

        expect(after).not.toBe(before);
    });

    it('changes the pytest hash of a member in the graph built before a conftest.py in a folder above it', async ({ workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['pytest>=8']), ...fixtures.TESTED });
        const graph = await workspace.graph(python);
        const before = await workspace.hashed({ graph, project: 'library', target: 'test' });

        await workspace.write({ 'proj/conftest.py': '' }).graph(python);

        const after = await workspace.hashed({ graph, project: 'library', target: 'test' });

        expect(after).not.toBe(before);
    });

    it('excludes nested own members from parent ty raw fileset globs while tracking them through project-scoped inputs', async ({ workspace }) => {
        workspace.write({
            'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*","!{projectRoot}/README.md"]}}',
            'nested/owner/pyproject.toml': '[project]\nname = "owner"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ["ty"]\n\n[tool.uv.workspace]\nmembers = ["child"]\n',
            'nested/owner/child/pyproject.toml': `[project]\nname = "child"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${fixtures.BUILT}`,
            'nested/owner/child/src/child/__init__.py': 'VALUE = 1\n',
            'nested/owner/child/README.md': '# child\n',
        });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'nested/owner') }));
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

    it('excludes nested foreign uv workspaces from member mypy, vulture, and pytest inputs', async ({ workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['mypy', 'vulture', 'pytest>=8']), ...fixtures.TESTED });
        workspace.write({
            'proj/library/foreign/pyproject.toml': '[project]\nname = "foreign"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[tool.uv.workspace]\nmembers = []\n',
            'proj/library/foreign/src/foreign/__init__.py': 'X = 1\n',
        });
        execFileSync(...workspace.spawned('uv', ['lock', '--offline', '--quiet'], { cwd: join(workspace.root, 'proj/library/foreign') }));
        const graph = await workspace.graph(python);
        const [beforeCheck, beforeTest] = await Promise.all([workspace.hashed({ graph, project: 'library', target: 'check' }), workspace.hashed({ graph, project: 'library', target: 'test' })]);

        const edited = await workspace.write({ 'proj/library/foreign/src/foreign/__init__.py': 'X = 2\n' }).graph(python);
        const [afterCheck, afterTest] = await Promise.all([workspace.hashed({ graph: edited, project: 'library', target: 'check' }), workspace.hashed({ graph: edited, project: 'library', target: 'test' })]);

        expect(graph.nodes['library']?.data.targets?.['check']?.inputs).toContain('!{workspaceRoot}/proj/library/foreign/**/*');
        expect(graph.nodes['library']?.data.targets?.['test']?.inputs).toContain('!{workspaceRoot}/proj/library/foreign/**/*');
        expect([afterCheck === beforeCheck, afterTest === beforeTest]).toStrictEqual([true, true]);
    });

    it('ignores Typing :: Stubs Only packages in pytest inputs while keeping them in mypy inputs', async ({ workspace }) => {
        fixtures.locked(workspace, { ...fixtures.workspacedUv(['mypy', 'pytest>=8', 'words-stubs'], ['words-stubs']), ...STUBS, ...fixtures.TESTED });
        const graph = await workspace.graph(python);
        const [beforeCheck, beforeTest] = await Promise.all([workspace.hashed({ graph, project: 'library', target: 'check' }), workspace.hashed({ graph, project: 'library', target: 'test' })]);

        const edited = await workspace.write({ 'proj/words-stubs/src/words-stubs/__init__.pyi': 'WORD: int\n' }).graph(python);
        const [afterCheck, afterTest] = await Promise.all([workspace.hashed({ graph: edited, project: 'library', target: 'check' }), workspace.hashed({ graph: edited, project: 'library', target: 'test' })]);

        expect([afterCheck !== beforeCheck, afterTest === beforeTest]).toStrictEqual([true, true]);
    });
});
