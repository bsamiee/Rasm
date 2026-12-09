import { assert, describe, expect, it } from '@effect/vitest';
import type { NxJsonConfiguration, ProjectGraph, Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import PythonVersionActions from '@rasm/nx-python/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Arbitrary, Array, Effect, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'packages/my-lib/pyproject.toml';
const DEPENDENCY = { 'packages/dependency/pyproject.toml': '[project]\nname = "dependency"\nversion = "1.0.0"\n' };
const GRAPH: ProjectGraph = {
    nodes: {
        'my-lib': { name: 'my-lib', type: 'lib', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions: { lock: 'uv.lock' } } } } },
        dependency: { name: 'dependency', type: 'lib', data: { root: 'packages/dependency' } },
    },
    dependencies: {},
};
const SPELLED = { alpha: 'a', beta: 'b', rc: 'rc' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Release = Schema.Struct({
    release: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]),
    pre: Schema.UndefinedOr(Schema.Tuple([Schema.Literals(Struct.keys(SPELLED)), Schema.Natural])),
});
const RELEASES = Arbitrary.schema(Release).pipe(
    Arbitrary.map(({ release, pre }) => ({
        semver: [release.join('.'), ...Array.fromNullishOr(pre).map((held) => held.join('.'))].join('-'),
        pep440: [release.join('.'), ...Array.fromNullishOr(pre).map(([id, number]) => `${SPELLED[id]}${number}`)].join(''),
    })),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const versioned = async (files: Record.ReadonlyRecord<string, string>, release?: NxJsonConfiguration['release']) => {
    const tree: Tree = createTreeWithEmptyWorkspace();
    Record.toEntries(files).forEach(([path, text]) => tree.write(path, text));
    return { tree, actions: await Workspace.versionActions(PythonVersionActions, { tree, graph: GRAPH, project: 'my-lib', release }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project version', () => {
    const propTree = createTreeWithEmptyWorkspace();
    propTree.write(MANIFEST, '');
    const initialized = Workspace.versionActions(PythonVersionActions, { tree: propTree, graph: GRAPH, project: 'my-lib' });

    it.effect.prop(
        'writes any SemVer release or alpha, beta, or rc prerelease in PEP 440 spelling into version field only and reads same version back',
        { version: RELEASES, ending: Schema.Literals(['\n', '\r\n']) },
        Effect.fnUntraced(function* ({ version: { semver, pep440 }, ending }) {
            const before = ['# manifest', '[project]', 'name    = "my-lib"', 'version = "1.0.0" # moved by nx release', 'dependencies = ["requests>=2.31"]', ''].join(ending);
            propTree.write(MANIFEST, before);
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, semver));

            assert.deepStrictEqual([propTree.read(MANIFEST, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [before.replace('"1.0.0"', `"${pep440}"`), { currentVersion: semver, manifestPath: MANIFEST }]);
        }),
        { arbitrary: { seed: 42_009 } },
    );

    it('refuses to read a source version SemVer cannot state, naming it', async () => {
        expect.hasAssertions();

        const versions = ['1!1.0.0', '1.0.0.post1', '1.0.0.dev1', '1.0.0+local', '1.0.0.1'];

        const refusals = await Promise.allSettled(
            versions.map(async (version) => {
                const { tree, actions } = await versioned({ [MANIFEST]: `[project]\nname = "my-lib"\nversion = "${version}"\n` });
                return actions.readCurrentVersionFromSourceManifest(tree);
            }),
        );

        expect(refusals).toMatchObject(versions.map((version): { readonly reason: { readonly message: unknown } } => ({ reason: { message: expect.stringContaining(version) } })));
    });
});

describe('dependency requirements', () => {
    it('preserves satisfied ranges and updates exact pins by default (O11 preserveMatchingDependencyRanges)', async () => {
        const { tree, actions } = await versioned({
            ...DEPENDENCY,
            [MANIFEST]:
                '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==1.0.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]>=1.0,<3 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
        });

        await actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.5.0' });

        expect(tree.read(MANIFEST, 'utf-8')).toBe(
            '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==2.5.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]>=1.0,<3 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
        );
    });

    it('throws when preserveMatchingDependencyRanges is enabled and the bumped version falls outside a declared range, leaving the manifest unchanged', async () => {
        const manifest = '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0,<2"]\n';
        const { tree, actions } = await versioned({ ...DEPENDENCY, [MANIFEST]: manifest });

        await expect(actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.0.0' })).rejects.toThrow(/"preserveMatchingDependencyRanges" is enabled for "dependencies"/u);
        expect(tree.read(MANIFEST, 'utf-8')).toBe(manifest);
    });

    it('honors per-collection preserveMatchingDependencyRanges lists (O11 mapping: dependencies, optionalDependencies, devDependencies)', async () => {
        const { tree, actions } = await versioned(
            {
                ...DEPENDENCY,
                [MANIFEST]: '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0.0,<3"]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=1.0"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3"]\n',
            },
            { projects: ['my-lib'], projectsRelationship: 'independent', version: { preserveMatchingDependencyRanges: ['dependencies'] } },
        );

        await actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.5.0' });

        expect(tree.read(MANIFEST, 'utf-8')).toBe('[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0.0,<3"]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=2.5"]\n\n[dependency-groups]\ndev = ["dependency>=2.5.0,<3"]\n');
    });

    it('moves the lower bound of every bounded requirement when preserveMatchingDependencyRanges is false, keeping the rest of the text', async () => {
        const { tree, actions } = await versioned(
            {
                ...DEPENDENCY,
                [MANIFEST]:
                    '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==1.0.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=1.0 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=1.0.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
            },
            { projects: ['my-lib'], projectsRelationship: 'independent', version: { preserveMatchingDependencyRanges: false } },
        );

        await actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.5.0' });

        expect(tree.read(MANIFEST, 'utf-8')).toBe(
            '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = [\n    "dependency==2.5.0", # sibling\n    "requests>=2.31",\n]\n\n[project.optional-dependencies]\nfast = ["Dependency[speed]~=2.5 ; python_version >= \'3.13\'"]\n\n[dependency-groups]\ndev = ["dependency>=2.5.0,<3", { include-group = "lint" }]\nlint = ["dependency"]\n',
        );
    });

    it('refuses a requirement the moved bound excludes when preserveMatchingDependencyRanges is false, leaving the manifest unchanged', async () => {
        const manifest = '[project]\nname = "my-lib"\nversion = "1.0.0"\ndependencies = ["dependency>=1.0,<2"]\n';
        const { tree, actions } = await versioned({ ...DEPENDENCY, [MANIFEST]: manifest }, { projects: ['my-lib'], projectsRelationship: 'independent', version: { preserveMatchingDependencyRanges: false } });

        await expect(actions.updateProjectDependencies(tree, GRAPH, { dependency: '2.0.0' })).rejects.toThrow('dependency>=1.0,<2: excludes the released 2.0.0 once each lower bound moves to it');
        expect(tree.read(MANIFEST, 'utf-8')).toBe(manifest);
    });
});
