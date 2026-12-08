import { execFileSync } from 'node:child_process';
import { basename, join, posix } from 'node:path';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run';
import type { Workspace } from '@rasm/testing/workspace';
import { pipe, Predicate, Record, String, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MEMBERS = {
    'pyproject.toml': '[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = []\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n',
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'proj/application/pyproject.toml': `[project]\nname = "application"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["library"]\n\n[project.scripts]\napplication = "application:main"\n\n[tool.uv.sources]\nlibrary = { workspace = true }\n${uv.built}`,
    'proj/internal/pyproject.toml': `[project]\nname = "internal"\nversion = "0.1.0"\nrequires-python = ">=3.13"\nclassifiers = ["Private :: Do Not Upload"]\n${uv.built}`,
    'proj/virtual/pyproject.toml': '[project]\nname = "virtual"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n',
};
const VIRTUAL = { 'pyproject.toml': '[tool.uv.workspace]\nmembers = ["library"]\n', 'library/pyproject.toml': '[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n' };
const WORDS = {
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["terms", "words"]\n\n[tool.uv.sources]\nterms = { workspace = true }\n${uv.built}`,
    'proj/terms/pyproject.toml': `[project]\nname = "terms"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'vendor/words/pyproject.toml': `[project]\nname = "words"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[tool.uv.workspace]\nmembers = []\n${uv.built}`,
    'other/words/pyproject.toml': `[project]\nname = "words"\nversion = "0.2.0"\nrequires-python = ">=3.13"\n${uv.built}`,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const locked = (workspace: Workspace, folder = '.') => execFileSync(...workspace.spawned('uv', ['lock', '--offline', '--quiet'], { cwd: join(workspace.root, folder) }));

const sourced = (folder: string) => ({ 'pyproject.toml': `[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n\n[tool.uv.sources]\nwords = { path = "${folder}" }\n` });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('uv roots without a project table', () => {
    test.for([
        { case: 'a nested folder, by the folder', folder: 'nested/proj', files: {}, name: 'proj', checkTarget: 'check' },
        { case: 'the Nx workspace root, by the project.json beside it', folder: '.', files: { 'project.json': '{ "name": "named" }' }, name: 'named', checkTarget: 'check--python' },
        { case: 'the Nx workspace root, by the package.json beside it', folder: '.', files: { 'package.json': '{ "name": "packaged" }' }, name: 'packaged', checkTarget: 'check--python' },
    ])('are a project owning the lock check and upgrade, named in $case', async ({ folder, files, name, checkTarget }, { workspace }) => {
        locked(workspace.write({ ...Record.mapKeys(VIRTUAL, (file) => posix.join(folder, file)), ...files }), folder);

        const graph = await workspace.graph(python);
        const result = await workspace.execute(runCommands, { graph, project: name, target: checkTarget });

        expect([graph.nodes[name]?.data.root, result.success, 'upgrade--uv' in (graph.nodes[name]?.data.targets ?? {})]).toStrictEqual([folder, true, true]);
    });

    test('are a project named by the folder at an Nx workspace root no other plugin names', async ({ workspace }) => {
        locked(workspace.write(VIRTUAL));

        const graph = await workspace.graph(python);

        expect(Record.map(graph.nodes, ({ data: { root, targets = {} } }) => [root, 'check--python' in targets])).toStrictEqual({ library: ['library', false], [basename(workspace.root)]: ['.', true] });
    });
});

describe('uv workspace members', () => {
    test('gives each member the delivery targets its manifest allows, with only the bare release tag and zero technology:* tags', async ({ workspace }) => {
        locked(workspace.write({ ...MEMBERS, 'nx.json': '{"release":{"projects":["tag:release"]}}' }));

        const graph = await workspace.graph(python);

        expect(
            Record.map(graph.nodes, ({ data: { targets = {}, tags = [], metadata } }) => ({
                released: tags.includes('release'),
                fabricatedTags: tags.filter(pipe(String.startsWith('technology:'), Predicate.or(String.startsWith('os:')), Predicate.or(String.startsWith('host:')))),
                technologies: metadata?.technologies ?? [],
                lock: 'check--python' in targets,
                build: 'build' in targets && 'attach' in targets,
                install: 'install' in targets,
                publish: 'nx-release-publish' in targets,
            })),
        ).toStrictEqual({
            'uv-tutorial': { released: false, fabricatedTags: [], technologies: ['python'], lock: true, build: false, install: false, publish: false },
            library: { released: true, fabricatedTags: [], technologies: ['python'], lock: false, build: true, install: false, publish: true },
            application: { released: true, fabricatedTags: [], technologies: ['python'], lock: false, build: true, install: true, publish: true },
            internal: { released: true, fabricatedTags: [], technologies: ['python'], lock: false, build: true, install: false, publish: false },
            virtual: { released: false, fabricatedTags: [], technologies: ['python'], lock: false, build: false, install: false, publish: false },
        });
        expect(graph.nodes['library']?.data.targets?.['nx-release-publish']?.dependsOn).toContain('build');
    });

    test('absorbs Pixi root targets (upgrade--pixi and clean -c cache pixi clean) when a pixi.lock exists', async ({ workspace }) => {
        locked(workspace.write({ ...MEMBERS, '.config/pixi.toml': '[workspace]\nname = "repo"\n', '.config/pixi.lock': 'version: 6\n' }));

        const graph = await workspace.graph(python);
        const rootNode = graph.nodes['uv-tutorial']?.data;

        expect(rootNode?.metadata?.technologies).toStrictEqual(['python', 'pixi']);
        expect(rootNode?.targets?.['upgrade--pixi']).toMatchObject({
            executor: '@rasm/nx:upgrade',
            options: { cwd: '.', commands: [{ apply: ['pixi', 'update', '--manifest-path', '.config/pixi.toml'], preview: ['pixi', 'update', '--manifest-path', '.config/pixi.toml', '--dry-run'] }] },
        });
        expect(rootNode?.targets?.['clean']).toMatchObject({
            executor: '@rasm/nx:clean',
            options: { cacheCommands: [{ command: ['pixi', 'clean', '--manifest-path', '.config/pixi.toml'], cwd: '.' }] },
            configurations: { cache: { cache: true } },
        });
    });

    test.for([
        { case: 'locked manifests', edit: {}, success: true },
        { case: 'a dependency added after locking', edit: { 'nested/proj/proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["internal"]\n\n[tool.uv.sources]\ninternal = { workspace = true }\n${uv.built}` }, success: false },
    ])('checks the lock of a nested workspace from its own folder, given $case', async ({ edit, success }, { workspace }) => {
        locked(workspace.write(Record.mapKeys(MEMBERS, (file) => `nested/proj/${file}`)), 'nested/proj');
        const graph = await workspace.write(edit).graph(python);

        const ran = await workspace
            .execute(runCommands, { graph, project: 'uv-tutorial', target: 'check' })
            .then(() => true)
            .catch(() => false);

        expect(ran).toBe(success);
        expect(graph.nodes['library']?.data.release?.version?.versionActionsOptions).toStrictEqual({ lock: 'nested/proj/uv.lock' });
    });

    test('gives a member a dependency on each member its manifest declares and on none its dependency groups alone install', async ({ workspace }) => {
        locked(
            workspace.write({
                ...MEMBERS,
                'pyproject.toml': '[project]\nname = "uv-tutorial"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["library"]\n\n[dependency-groups]\ndev = ["internal"]\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n\n[tool.uv.sources]\nlibrary = { workspace = true }\ninternal = { workspace = true }\n',
            }),
        );

        const graph = await workspace.graph(python);

        expect(graph.dependencies['uv-tutorial']?.map(({ target }) => target)).toStrictEqual(['library']);
    });

    test('links a member to a dependency a project.json renames', async ({ workspace }) => {
        locked(workspace.write({ ...MEMBERS, 'proj/library/project.json': '{ "name": "renamed" }' }));

        const graph = await workspace.graph(python);

        expect(graph.dependencies['application']?.map(({ target }) => target)).toStrictEqual(['renamed']);
    });

    test('reads and links the literal member folder when its name is also a glob', async ({ workspace }) => {
        locked(
            workspace.write({
                ...Record.mapKeys(MEMBERS, (file) => file.replace('proj/library/', 'proj/[infra]/')),
                'proj/i/pyproject.toml': '[project]\nname = "unrelated"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n',
            }),
        );

        const graph = await workspace.graph(python);

        expect([graph.dependencies['application']?.map(({ target }) => target), 'nx-release-publish' in (graph.nodes['library']?.data.targets ?? {})]).toStrictEqual([['library'], true]);
    });

    test.for([
        { case: 'gains', before: 'other/words', after: 'vendor/words', edges: [['terms'], ['terms', 'words']] },
        { case: 'loses', before: 'vendor/words', after: 'other/words', edges: [['terms', 'words'], ['terms']] },
    ])('rebuilds over the cached graph the dependency of a member that the source mapping of the root manifest $case', async ({ before, after, edges }, { workspace }) => {
        locked(workspace.write({ ...WORDS, ...sourced(before) }), 'vendor/words');
        locked(workspace);
        const first = await workspace.built(python);

        locked(workspace.write(sourced(after)));
        const second = await workspace.built(python, undefined, first.projectFileMapCache);

        expect([first, second].map(({ projectGraph }) => (projectGraph.dependencies['library'] ?? []).map(Struct.get('target')).toSorted())).toStrictEqual(edges);
    });
});
