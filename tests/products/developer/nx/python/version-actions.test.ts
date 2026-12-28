import { execFileSync } from 'node:child_process';
import { readdir } from 'node:fs/promises';
import { join, normalize, posix } from 'node:path';
import { assert, it } from '@effect/vitest';
import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import python from '@rasm/nx-python';
import PythonVersionActions, { afterAllProjectsVersioned } from '@rasm/nx-python/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Arbitrary, Array, Effect, Schema, Struct } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/uv-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const GRAPH = { nodes: { 'my-lib': { name: 'my-lib', type: 'lib', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions: { lock: 'uv.lock' } } } } }, dependency: { name: 'dependency', type: 'lib', data: { root: 'packages/dependency' } } }, dependencies: {} } satisfies ProjectGraph;
const MANIFEST = posix.join(GRAPH.nodes['my-lib'].data.root, 'pyproject.toml');
const SPELLED = { alpha: 'a', beta: 'b', rc: 'rc' } as const;
const BOUNDED = '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0,<2"]\n';
const RELEASES = Arbitrary.schema(Schema.Struct({ release: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]), pre: Schema.UndefinedOr(Schema.Tuple([Schema.Literals(Struct.keys(SPELLED)), Schema.Natural])) })).pipe(
    Arbitrary.map(({ release, pre }) => ({ semver: [release.join('.'), ...Array.fromNullishOr(pre).map((prerelease) => prerelease.join('.'))].join('-'), pep440: [release.join('.'), ...Array.fromNullishOr(pre).map(([id, number]) => `${SPELLED[id]}${number}`)].join('') })),
);

const versioned = async (manifest: string, preserveMatchingDependencyRanges?: NonNullable<NonNullable<NxJsonConfiguration['release']>['version']>['preserveMatchingDependencyRanges']) => {
    const tree = createTreeWithEmptyWorkspace();
    tree.write(MANIFEST, manifest);
    tree.write(posix.join(GRAPH.nodes.dependency.data.root, 'pyproject.toml'), '[project]\nname = "dependency"\nversion = "1.0.0"\n');
    return { tree, actions: await Workspace.versionActions(PythonVersionActions, { tree, graph: GRAPH, project: 'my-lib', release: preserveMatchingDependencyRanges === undefined ? undefined : { projects: ['my-lib'], projectsRelationship: 'independent', version: { preserveMatchingDependencyRanges } } }) };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'writes any SemVer release or alpha, beta, or rc prerelease in PEP 440 spelling into the version field alone and reads the SemVer back',
    { version: RELEASES, ending: Schema.Literals(['\n', '\r\n']) },
    Effect.fnUntraced(function* ({ version: { semver, pep440 }, ending }) {
        const before = ['# manifest', '[project]', 'name    = "my-lib"', 'version = "1.0.0" # moved by nx release', 'dependencies = ["requests>=2.31"]', ''].join(ending);
        const { tree, actions } = yield* Effect.promise(() => versioned(before));

        yield* Effect.promise(() => actions.updateProjectVersion(tree, semver));

        assert.deepStrictEqual([tree.read(MANIFEST, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [before.replace('"1.0.0"', `"${pep440}"`), { currentVersion: semver, manifestPath: MANIFEST }]);
    }),
);

it.for(['1!1.0.0', '1.0.0.post1', '1.0.0.dev1', '1.0.0+local', '1.0.0.1'])('refuses to read the source version %s, which SemVer cannot state, naming it', async (version) => {
    const { tree, actions } = await versioned(`[project]\nname = "my-lib"\nversion = "${version}"\n`);

    await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(version);
});

it.for([
    {
        ranges: 'preserved by default',
        preserve: undefined,
        before: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==1.0.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]>=1.0,<3 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
        after: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==2.5.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]>=1.0,<3 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
    },
    {
        ranges: 'preserved for dependencies alone',
        preserve: ['dependencies' as const],
        before: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0.0,<3"]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=1.0"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3"]\n',
        after: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0.0,<3"]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=2.5"]\n\n[dependency-groups]\ndev = ["dependency>=2.5.0,<3"]\n',
    },
    {
        ranges: 'never preserved',
        preserve: false,
        before: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==1.0.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=1.0 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
        after: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==2.5.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=2.5 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=2.5.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
    },
])('moves the requirements on a sibling released at 2.5.0 with ranges $ranges, keeping the rest of the text', async ({ preserve, before, after }) => {
    const { tree, actions } = await versioned(before, preserve);

    await actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.5.0' });

    expect(tree.read(MANIFEST, 'utf-8')).toBe(after);
});

it.for([
    { ranges: 'preserved', preserve: undefined, refusal: (): unknown => expect.stringContaining('"preserveMatchingDependencyRanges" is enabled for "dependencies"') },
    { ranges: 'never preserved', preserve: false, refusal: () => `${MANIFEST}: refused (dependency>=1.0,<2: excludes the released 2.0.0 once each lower bound moves to it)` },
])('refuses a release a bounded requirement excludes with ranges $ranges, leaving the manifest alone', async ({ preserve, refusal }) => {
    const { tree, actions } = await versioned(BOUNDED, preserve);

    await expect(actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.0.0' })).rejects.toMatchObject({ message: refusal() });
    expect(tree.read(MANIFEST, 'utf-8')).toBe(BOUNDED);
});

it('refuses a bounded dependency at a version SemVer cannot state, naming it, and still lists it for a release beside them', async () => {
    const { tree, actions } = await versioned(BOUNDED);
    tree.write(posix.join(GRAPH.nodes.dependency.data.root, 'pyproject.toml'), '[project]\nname = "dependency"\nversion = "2.0.dev1"\n');
    const edges = { ...GRAPH, dependencies: { 'my-lib': [{ source: 'my-lib', target: 'dependency', type: 'static' }] } };

    await expect(actions.readCurrentVersionOfDependency(tree, edges, 'dependency')).rejects.toMatchObject({ reason: { _tag: 'Unsupported', actual: '2.0.dev1' } });
    await expect(actions.readDependencies(tree, edges)).resolves.toStrictEqual(edges.dependencies['my-lib']);
});

test('reads as dependencies the members uv export lists, and none project.json alone declares', async ({ workspace, lock, member }) => {
    lock({
        'pyproject.toml': { tool: { uv: { workspace: { members: ['packages/*'] } } } },
        ...member('packages/library'),
        ...member('packages/internal'),
        ...member('packages/application', { project: { dependencies: ['library>=0.1.0'] }, tool: { uv: { sources: { library: { workspace: true } } } } }),
        'packages/application/project.json': '{ "implicitDependencies": ["internal", "library"] }',
    });
    const graph = await workspace.graph(python);
    const tree = new FsTree(workspace.root, false);
    const actions = await Workspace.versionActions(PythonVersionActions, { tree, graph, project: 'application' });

    const dependencies = await actions.readDependencies(tree, graph);

    const exported = execFileSync(...workspace.spawned('uv', ['export', '--frozen', '--package', 'application', '--no-hashes', '--no-emit-project', '--quiet'], { encoding: 'utf-8' }));

    expect(dependencies.map(({ target }) => graph.nodes[target]?.data.root)).toStrictEqual(exported.split('\n').flatMap((row) => (row.startsWith('-e ') ? [normalize(row.slice('-e '.length))] : [])));
});

test('reads versions from the installation index without treating its files as published to the upload destination', async ({ workspace, write, lock, member }) => {
    const wheels = join(workspace.root, 'nested/proj/wheels');
    lock({ 'nested/proj/wheels/.keep': '', 'nested/proj/pyproject.toml': { tool: { uv: { workspace: { members: ['packages/my-lib'] }, 'no-index': true, 'find-links': ['wheels'] } } }, ...member('nested/proj/packages/my-lib', { project: { name: 'My_Lib', version: '1.2.3rc1' } }) }, 'nested/proj');
    const tree = new FsTree(workspace.root, false);
    const actions = await Workspace.versionActions(PythonVersionActions, { tree, graph: await workspace.graph(python), project: 'my-lib' });

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', null);

    await write(member('released', { project: { name: 'my-lib', version: '1.2.3rc1' } })).run('uv', ['build', '--quiet', '--out-dir', wheels], { cwd: join(workspace.root, 'released') });
    const files = await readdir(wheels);
    const distributions = files.filter((file) => file.endsWith('.whl') || file.endsWith('.tar.gz'));

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', '1.2.3-rc.1');
    await expect(Promise.all(distributions.map((file) => actions.readCurrentVersionFromRegistry(tree, { file })))).resolves.toStrictEqual([null, null]);
});

test('selects the newest release when uv resolves different versions for different Python interpreters', async ({ workspace, write, member }) => {
    const releases = await Promise.all(
        [
            { version: '1.9.0', 'requires-python': '>=3' },
            { version: '1.10.0', 'requires-python': '>=4' },
        ].map(async (release) => {
            const cwd = join(workspace.root, release.version);
            await write(member(release.version, { project: { name: 'my-lib', ...release } })).run('uv', ['build', '--sdist', '--python', '3', '--no-create-gitignore', '--quiet'], { cwd });
            const [file] = await readdir(join(cwd, 'dist'));
            return `<a href="${release.version}/dist/${file}" data-requires-python="${release['requires-python']}">${file}</a>`;
        }),
    );
    write({ ...member(GRAPH.nodes['my-lib'].data.root), 'pyproject.toml': { tool: { uv: { 'no-index': true, 'find-links': ['index.html'] } } }, 'index.html': releases.join('\n') });
    const tree = new FsTree(workspace.root, false);
    const actions = await Workspace.versionActions(PythonVersionActions, { tree, graph: GRAPH, project: 'my-lib' });

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', '1.10.0');
});

test('writes the lock of a moved version where UV_FROZEN and UV_LOCKED forbid it', async ({ workspace, write, lock, member }) => {
    lock({ 'pyproject.toml': { tool: { uv: { workspace: { members: ['packages/my-lib'] } } } }, ...member('packages/my-lib') });
    write(member('packages/my-lib', { project: { version: '0.2.0' } }));
    vi.stubEnv('UV_FROZEN', '1');
    vi.stubEnv('UV_LOCKED', '1');

    await expect(afterAllProjectsVersioned(workspace.root, { verbose: false, dryRun: false })).resolves.toStrictEqual({ changedFiles: ['uv.lock'], deletedFiles: [] });

    execFileSync(...workspace.spawned('uv', ['lock', '--check', '--offline', '--quiet'], { env: { UV_FROZEN: undefined, UV_LOCKED: undefined } }));
});
