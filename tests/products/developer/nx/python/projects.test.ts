import { readFileSync } from 'node:fs';
import { basename, join, posix } from 'node:path';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Record, Struct } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const EXITED = { errors: [{ reason: { _tag: 'Exited', code: 1 } }] };
const VERSION = { version: '0.1.0' };
const VIRTUAL = { 'pyproject.toml': { tool: { uv: { workspace: { members: ['library'] } } } }, 'library/pyproject.toml': { project: { name: 'library', ...VERSION, 'requires-python': '>=3.13' } } };
const SOURCED = { tool: { uv: { sources: { library: { workspace: true } } } } };

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { root: 'a nested folder, by the folder', folder: 'nested/proj', files: {}, name: 'proj' },
    { root: 'the Nx workspace root, by the folder when no other manifest names it', folder: '.', files: {}, name: undefined },
    { root: 'the Nx workspace root, by its project.json', folder: '.', files: { 'project.json': '{ "name": "named" }' }, name: 'named' },
    { root: 'the Nx workspace root, by its package.json', folder: '.', files: { 'package.json': '{ "name": "packaged" }' }, name: 'packaged' },
])('makes a uv root without a project table a project whose lock check passes, named at $root', async ({ folder, files, name: stated }, { workspace, lock }) => {
    const name = stated ?? basename(workspace.root);
    lock({ ...Record.mapKeys(VIRTUAL, (file) => posix.join(folder, file)), ...files }, folder);

    const graph = await workspace.graph(python);

    expect(graph.nodes[name]?.data.root).toBe(folder);
    await expect(workspace.execute(runCommands, { graph, project: name, target: 'check' })).resolves.toMatchObject({ success: true });
});

test('gives each member the delivery its manifest allows: packaged members build and release, scripts install, private classifiers stay unpublished', async ({ workspace, lock, member }) => {
    lock({
        'nx.json': '{ "release": { "projects": ["tag:release"] } }',
        'pyproject.toml': { project: { name: 'uv-tutorial', ...VERSION, 'requires-python': '>=3.13' }, tool: { uv: { workspace: { members: ['proj/*'] } } } },
        ...member('proj/library'),
        ...member('proj/application', { project: { dependencies: ['library'], scripts: { application: 'application:main' } }, ...SOURCED }),
        ...member('proj/internal', { project: { classifiers: ['Private :: Do Not Upload'] } }),
        'proj/virtual/pyproject.toml': { project: { name: 'virtual', ...VERSION, 'requires-python': '>=3.13' } },
    });

    const graph = await workspace.graph(python);

    expect(Record.map(graph.nodes, ({ data: { targets = {}, tags = [] } }) => ({ released: tags.includes('release'), build: 'build' in targets, install: 'install' in targets, publish: 'nx-release-publish' in targets }))).toStrictEqual({
        'uv-tutorial': { released: false, build: false, install: false, publish: false },
        library: { released: true, build: true, install: false, publish: true },
        application: { released: true, build: true, install: true, publish: true },
        internal: { released: true, build: true, install: false, publish: false },
        virtual: { released: false, build: false, install: false, publish: false },
    });
});

test.for([
    { manifests: 'as locked', dependencies: [], outcome: { status: 'fulfilled', value: { success: true } } },
    { manifests: 'after a member gains a dependency uv lock never saw', dependencies: ['internal'], outcome: { status: 'rejected', reason: EXITED } },
])('checks the lock of a nested uv workspace from its own folder, with manifests $manifests', async ({ dependencies, outcome }, { workspace, write, lock, member }) => {
    const nested = (files: Parameters<typeof write>[0]) => Record.mapKeys(files, (file) => posix.join('nested/proj', file));
    lock(nested({ 'pyproject.toml': { project: { name: 'uv-tutorial', ...VERSION, 'requires-python': '>=3.13' }, tool: { uv: { workspace: { members: ['proj/*'] } } } }, ...member('proj/library'), ...member('proj/internal') }), 'nested/proj');
    write(nested(member('proj/library', { project: { dependencies }, tool: { uv: { sources: { internal: { workspace: true } } } } })));
    const graph = await workspace.graph(python);

    await expect(Promise.allSettled([workspace.execute(runCommands, { graph, project: 'uv-tutorial', target: 'check' })])).resolves.toMatchObject([outcome]);
});

test('links a member to each member its manifest depends on and to none its dependency groups alone install', async ({ workspace, lock, member }) => {
    lock({
        'pyproject.toml': { project: { name: 'uv-tutorial', ...VERSION, 'requires-python': '>=3.13', dependencies: ['library'] }, 'dependency-groups': { dev: ['internal'] }, tool: { uv: { workspace: { members: ['proj/*'] }, sources: { library: { workspace: true }, internal: { workspace: true } } } } },
        ...member('proj/library'),
        ...member('proj/internal'),
    });

    const graph = await workspace.graph(python);

    expect(graph.dependencies['uv-tutorial']?.map(Struct.get('target'))).toStrictEqual(['library']);
});

test('links a dependency by its Nx project name and reinstalls it by its distribution name', async ({ workspace, lock, member }) => {
    lock({ 'pyproject.toml': { tool: { uv: { workspace: { members: ['proj/*'] } } } }, ...member('proj/library'), ...member('proj/application', { project: { dependencies: ['library'], scripts: { application: 'application:main' } }, ...SOURCED }), 'proj/library/project.json': '{ "name": "renamed" }' });

    const graph = await workspace.graph(python);

    expect(graph.dependencies['application']?.map(Struct.get('target'))).toStrictEqual(['renamed']);
    expect(graph.nodes['application']?.data.targets?.['install']).toMatchObject({
        executor: '@rasm/nx:run',
        options: {
            commands: [
                { command: ['uv', '--color', 'never', 'export', '--locked', '--project', '.', '--package', 'application', '--no-default-groups', '--no-emit-project', '--no-editable', '--no-hashes', '--quiet', '--output-file', 'dist/requirements.txt'] },
                ['uv', 'tool', 'install', '--with-requirements', 'dist/requirements.txt', '--reinstall-package', 'application', '--reinstall-package', 'library', '--python', '>=3.13', 'proj/application'],
            ],
        },
    });
});

test('reads and links a member folder whose name is also a glob', async ({ workspace, lock, member }) => {
    lock({ 'pyproject.toml': { tool: { uv: { workspace: { members: ['proj/*'] } } } }, ...member('proj/[infra]', { project: { name: 'library' } }), ...member('proj/application', { project: { dependencies: ['library'] }, ...SOURCED }), ...member('proj/i', { project: { name: 'unrelated' } }) });

    const graph = await workspace.graph(python);

    expect([graph.dependencies['application']?.map(Struct.get('target')), graph.nodes['library']?.data.root]).toStrictEqual([['library'], 'proj/[infra]']);
});

test.for([
    { mapping: 'gains', before: 'other/words', after: 'vendor/words', edges: [['terms'], ['terms', 'words']] },
    { mapping: 'loses', before: 'vendor/words', after: 'other/words', edges: [['terms', 'words'], ['terms']] },
])('relinks over the cached graph a member whose dependency the root source mapping $mapping', async ({ before, after, edges }, { workspace, lock, member }) => {
    const sourced = (path: string) => ({ 'pyproject.toml': { project: { name: 'uv-tutorial', ...VERSION, 'requires-python': '>=3.13' }, tool: { uv: { workspace: { members: ['proj/*'] }, sources: { words: { path } } } } } });
    lock(
        {
            ...member('proj/library', { project: { dependencies: ['terms', 'words'] }, tool: { uv: { sources: { terms: { workspace: true } } } } }),
            ...member('proj/terms'),
            ...member('vendor/words', { tool: { uv: { workspace: { members: [] } } } }),
            ...member('other/words', { project: { version: '0.2.0' } }),
            ...sourced(before),
        },
        'vendor/words',
    );
    lock({});
    const first = await workspace.graph(python);

    lock(sourced(after));
    const second = await workspace.graph(python, undefined, first);

    expect([first, second].map(({ dependencies }) => (dependencies['library'] ?? []).map(Struct.get('target')).toSorted())).toStrictEqual(edges);
});

test('builds the graph from one uv read of each workspace, without resolving the Python interpreter', async ({ workspace, write, lock }) => {
    lock(
        Record.mapKeys(VIRTUAL, (file) => posix.join('nested/proj', file)),
        'nested/proj',
    );
    const calls = join(workspace.root, 'uv.txt');
    workspace.commands({ uv: `echo "$*" >> '${calls}'\nPATH="\${PATH#*:}" exec uv "$@"` }, { folder: join('tmp', 'uv') });

    const graph = await write({ 'nested/proj/.python-version': 'no-such-interpreter\n' }).graph(python);

    expect([graph.nodes['library']?.data.root, readFileSync(calls, 'utf-8')]).toStrictEqual(['nested/proj/library', expect.stringMatching(/^[^\n]*workspace metadata [^\n]*--frozen[^\n]*\n$/v)]);
});

test('reads again only the uv.lock that changed beside a cached sibling lock', async ({ workspace, lock }) => {
    lock(
        Record.mapKeys(VIRTUAL, (file) => posix.join('nested/proj', file)),
        'nested/proj',
    );
    lock({ 'nested/other/pyproject.toml': { tool: { uv: { workspace: { members: ['pkg'] } } } }, 'nested/other/pkg/pyproject.toml': { project: { name: 'pkg', ...VERSION } } }, 'nested/other');
    const first = await workspace.graph(python);

    lock({ 'nested/other/pyproject.toml': { tool: { uv: { workspace: { members: ['pkg', 'extra'] } } } }, 'nested/other/extra/pyproject.toml': { project: { name: 'extra', ...VERSION } } }, 'nested/other');
    const second = await workspace.graph(python, undefined, first);

    expect([first, second].map(({ nodes }) => Record.keys(nodes).toSorted())).toStrictEqual([
        ['library', 'other', 'pkg', 'proj'],
        ['extra', 'library', 'other', 'pkg', 'proj'],
    ]);
});

test('reads the workspace again once a member manifest declares scripts, which no lock states', async ({ workspace, write, lock, member }) => {
    lock({ ...VIRTUAL, ...member('library') });
    const before = await workspace.graph(python);

    const after = await write(member('library', { project: { scripts: { library: 'library:main' } } })).graph(python, undefined, before);

    expect([before, after].map((graph) => 'install' in (graph.nodes['library']?.data.targets ?? {}))).toStrictEqual([false, true]);
});

test.for([
    { change: 'added', files: { 'proj/added/pyproject.toml': { project: { name: 'added', ...VERSION, 'requires-python': '>=3.13' } } }, projects: ['added', 'library', 'removed', 'root'], reason: /Missing workspace member `added`/v },
    { change: 'removed', files: { 'proj/removed/pyproject.toml': null, 'proj/removed/src/removed/__init__.py': null }, projects: ['library', 'root'], reason: /removed without a pyproject\.toml/v },
])('keeps the members on disk as projects once one is $change without uv lock, warning once, failing the lock check, and withholding builds until a relock', async ({ files, projects, reason }, { workspace, write, lock, member }) => {
    lock({ 'pyproject.toml': { project: { name: 'root', ...VERSION, 'requires-python': '>=3.13' }, tool: { uv: { workspace: { members: ['proj/*'], exclude: ['proj/excluded'] } } } }, ...member('proj/library'), ...member('proj/removed'), 'proj/excluded/pyproject.toml': { project: { name: 'excluded', ...VERSION } } });
    const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);

    const graph = await write(files).graph(python);

    expect([Record.keys(graph.nodes).toSorted(), 'build' in (graph.nodes['library']?.data.targets ?? {})]).toStrictEqual([projects, false]);
    expect(warned.mock.calls).toStrictEqual([[expect.stringMatching(/^no checker, test, or build target from uv\.lock: /v)]]);
    expect(warned.mock.calls.flat().join('')).toMatch(reason);
    await expect(workspace.execute(runCommands, { graph, project: 'root', target: 'check' })).rejects.toMatchObject(EXITED);

    lock({});

    await expect(workspace.graph(python)).resolves.toHaveProperty(['nodes', 'library', 'data', 'targets', 'build']);
});

test('keeps the projects of every other lock while one lock fails to decode', async ({ workspace, lock }) => {
    lock(
        Record.mapKeys(VIRTUAL, (file) => posix.join('nested/proj', file)),
        'nested/proj',
    );
    workspace.write({ 'broken/pyproject.toml': '[project\nname = ', 'broken/uv.lock': 'version = 1\n' });

    const graphed = workspace.graph(python);

    await expect(graphed).rejects.toSatisfy(matchError(/^broken\/uv\.lock: undecodable \(broken\/pyproject\.toml\)/v));
    await expect(graphed).rejects.toHaveProperty(['cause', 'partialProjectConfigurationsResult', 'projects', 'nested/proj/library', 'name'], 'library');
});

test('reads each uv workspace from its own folder while UV_PROJECT names another', async ({ workspace, write, lock, member }) => {
    const other = { 'nested/other/pyproject.toml': { tool: { uv: { workspace: { members: ['pkg'] } } } }, 'nested/other/pkg/pyproject.toml': { project: { name: 'pkg', ...VERSION } } };
    lock({ 'pyproject.toml': { project: { name: 'root', ...VERSION, 'requires-python': '>=3.13' }, tool: { uv: { workspace: { members: ['proj/*'] } } } }, ...member('proj/library'), ...other });
    lock(other, 'nested/other');
    vi.stubEnv('UV_PROJECT', join(workspace.root, 'nested/other'));

    const graph = await workspace.graph(python);
    write({ 'nested/other/pyproject.toml': { tool: { uv: { workspace: { members: ['pkg', 'stale'] } } } }, 'nested/other/stale/pyproject.toml': { project: { name: 'stale', ...VERSION } } });

    expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['library', 'other', 'pkg', 'root']);
    await expect(workspace.execute(runCommands, { graph, project: 'root', target: 'check' })).resolves.toMatchObject({ success: true });
});
