import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { assert, effect } from '@effect/vitest';
import { DependencyType, type NxJsonConfiguration, type ProjectGraph, type Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import rust from '@rasm/nx-rust';
import RustVersionActions, { afterAllProjectsVersioned } from '@rasm/nx-rust/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Arbitrary, Effect, Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'packages/my-lib/Cargo.toml';
const graph: ProjectGraph = { nodes: { dependency: { name: 'dependency', type: 'lib', data: { root: 'packages/dependency' } } }, dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const actioned = (tree: Tree, project = 'my-lib', versionConfig?: NonNullable<NxJsonConfiguration['release']>['version']) =>
    Workspace.versionActions(RustVersionActions, {
        tree,
        graph: { nodes: { [project]: { name: project, type: 'lib', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions: { workspace: 'Cargo.toml', lock: 'Cargo.lock' } } } } } }, dependencies: {} },
        project,
        release: {
            groups: { crates: { projects: [project], projectsRelationship: 'independent', ...(versionConfig !== undefined && { version: versionConfig }) } },
        },
    });

const written = (files: Readonly<Record<string, string>>) => {
    const tree = createTreeWithEmptyWorkspace();
    Record.toEntries(files).forEach(([file, text]) => tree.write(file, text));
    return tree;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('requirement edits', () => {
    const propTree = written({ 'Cargo.toml': '[workspace]\nmembers = ["packages/*"]\n', 'packages/dependency/Cargo.toml': '[package]\nname = "dependency"\nversion = "1.0.0"\n', [MANIFEST]: '' });
    const initialized = actioned(propTree, 'my-lib', { preserveMatchingDependencyRanges: false });

    effect.prop(
        'moves only version literal of each requirement on released crate, whatever spacing and comments',
        { padding: Schema.Literals([' ', '  ', '    ']), comment: Schema.Union([Schema.Literal(''), Schema.String.check(Schema.isPattern(/^ # [a-z ]{0,12}$/u))]) },
        Effect.fnUntraced(function* ({ padding, comment }) {
            const before = [
                '[package]',
                'name = "my-lib"',
                'version = "1.0.0"',
                'edition = "2024"',
                '',
                '[dependencies]',
                `dependency${padding}= { path = "../dependency", version = "1.0.0" }${comment}`,
                `renamed${padding}= { package = "dependency", path = "../dependency", version = "1.0.0" }`,
                `serde${padding}= "1.0.0"${comment}`,
                '',
                '[dev-dependencies.tabled]',
                'package = "dependency"',
                'path    = "../dependency"',
                'version = "1.0.0"',
                '',
                "[target.'cfg(unix)'.build-dependencies]",
                `dependency${padding}= { path = "../dependency", version = "1.0.0" }`,
                '',
            ].join('\n');
            propTree.write(MANIFEST, before);
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectDependencies(propTree, graph, { dependency: '2.0.0' }));

            const after = propTree.read(MANIFEST, 'utf-8') ?? '';
            assert.deepStrictEqual([after.split('"2.0.0"').length - 1, after.replaceAll('"2.0.0"', '"1.0.0"'), after.includes(`serde${padding}= "1.0.0"`)], [4, before, true]);
        }),
        { arbitrary: { size: 15, seed: 42_007 } },
    );

    test('includes a renamed inherited crate in release and updates the workspace row selected by its alias', async ({ workspace }) => {
        const member = '[package]\nname = "my-lib"\nversion = "1.0.0"\nedition = "2024"\n\n[package.metadata.nx]\nimplicitDependencies = ["unrelated"]\n\n[target.\'cfg(unix)\'.dependencies]\nchosen.workspace = true\n';
        const shared = '[workspace]\nmembers = ["packages/*"]\nresolver = "3"\n\n[workspace.dependencies]\nunused = { package = "dependency", path = "packages/dependency", version = "~1.0.0" }\nchosen = { package = "dependency", path = "packages/dependency", version = "^1.0.0" }\n';
        const manifests = {
            'Cargo.toml': shared,
            [MANIFEST]: member,
            'packages/dependency/Cargo.toml': '[package]\nname = "dependency"\nversion = "1.0.0"\nedition = "2024"\n',
            'packages/unrelated/Cargo.toml': '[package]\nname = "unrelated"\nversion = "1.0.0"\nedition = "2024"\n',
        };
        const inferred = await workspace.write({ ...manifests, 'packages/my-lib/src/lib.rs': '', 'packages/dependency/src/lib.rs': '', 'packages/unrelated/src/lib.rs': '' }).graph(rust);
        const tree = written(manifests);
        const actions = await actioned(tree, 'my_lib', { preserveMatchingDependencyRanges: false });

        const dependencies = await actions.readDependencies(tree, inferred);
        const current = await actions.readCurrentVersionOfDependency(tree, inferred, 'dependency');
        await actions.updateProjectDependencies(tree, inferred, { dependency: '^2.0.0' });

        expect(dependencies.map(({ target, type }) => [target, type])).toStrictEqual([['dependency', DependencyType.implicit]]);
        expect(current).toStrictEqual({ currentVersion: '^1.0.0', dependencyCollection: 'target.cfg(unix).dependencies' });
        expect([tree.read(MANIFEST, 'utf-8'), tree.read('Cargo.toml', 'utf-8')]).toStrictEqual([member, shared.replace('^1.0.0', '^2.0.0')]);
    });
});

describe('preserveMatchingDependencyRanges', () => {
    test('preserves satisfied bare and caret ranges, throws on excluded ranges, and always rewrites exact requirements', async () => {
        const manifestText = ['[package]', 'name = "my-lib"', 'version = "1.0.0"', '', '[dependencies]', 'dependency = { path = "../dependency", version = "1.0.0" }', 'pinned = { package = "dependency", path = "../dependency", version = "=1.0.0" }', ''].join('\n');
        const tree = written({
            'Cargo.toml': '[workspace]\nmembers = ["packages/*"]\n',
            'packages/dependency/Cargo.toml': '[package]\nname = "dependency"\nversion = "1.0.0"\n',
            [MANIFEST]: manifestText,
        });
        const actions = await actioned(tree, 'my-lib', { preserveMatchingDependencyRanges: true });

        await actions.updateProjectDependencies(tree, graph, { dependency: '1.2.0' });

        expect(tree.read(MANIFEST, 'utf-8')).toBe(manifestText.replace('"=1.0.0"', '"1.2.0"'));
        await expect(actions.updateProjectDependencies(tree, graph, { dependency: '2.0.0' })).rejects.toThrow(/preserveMatchingDependencyRanges.*outside the current range/u);
    });

    test('honors the array form across dependencies, devDependencies, optionalDependencies, and inherited workspace dependencies', async () => {
        const member = [
            '[package]',
            'name = "my-lib"',
            'version = "1.0.0"',
            '',
            '[dependencies]',
            'runtime = { package = "dependency", path = "../dependency", version = "1.0.0" }',
            'opt = { package = "dependency", path = "../dependency", version = "1.0.0", optional = true }',
            '',
            '[dev-dependencies]',
            'shared_dev = { workspace = true }',
            '',
        ].join('\n');
        const rootManifest = '[workspace]\nmembers = ["packages/*"]\n\n[workspace.dependencies]\nshared_dev = { package = "dependency", path = "packages/dependency", version = "^1.0.0" }\n';
        const tree = written({
            'Cargo.toml': rootManifest,
            'packages/dependency/Cargo.toml': '[package]\nname = "dependency"\nversion = "1.0.0"\n',
            [MANIFEST]: member,
        });
        const actions = await actioned(tree, 'my-lib', { preserveMatchingDependencyRanges: ['dependencies', 'devDependencies'] });

        await actions.updateProjectDependencies(tree, graph, { dependency: '1.5.0' });

        expect(tree.read(MANIFEST, 'utf-8')).toBe(member.replace('version = "1.0.0", optional = true', 'version = "1.5.0", optional = true'));
        expect(tree.read('Cargo.toml', 'utf-8')).toBe(rootManifest);
        await expect(actions.updateProjectDependencies(tree, graph, { dependency: '2.0.0' })).rejects.toThrow(/preserveMatchingDependencyRanges/u);
    });

    test('keeps [workspace.dependencies] ranges intact during updateProjectVersion so dependent checks honor preserveMatchingDependencyRanges', async () => {
        const rootManifest = '[workspace]\nmembers = ["packages/*"]\n\n[workspace.dependencies]\ndependency = { path = "packages/dependency", version = "^1.0.0" }\n';
        const depManifest = '[package]\nname = "dependency"\nversion = "1.0.0"\n';
        const appManifest = '[package]\nname = "my-lib"\nversion = "1.0.0"\n\n[dependencies]\ndependency.workspace = true\n';
        const tree = written({ 'Cargo.toml': rootManifest, 'packages/dependency/Cargo.toml': depManifest, [MANIFEST]: appManifest });
        const depActions = await Workspace.versionActions(RustVersionActions, {
            tree,
            graph: { nodes: { dependency: { name: 'dependency', type: 'lib', data: { root: 'packages/dependency', release: { version: { versionActionsOptions: { workspace: 'Cargo.toml', lock: 'Cargo.lock' } } } } } }, dependencies: {} },
            project: 'dependency',
            release: {
                groups: { crates: { projects: ['dependency'], projectsRelationship: 'independent', version: { preserveMatchingDependencyRanges: true } } },
            },
        });
        const appActions = await actioned(tree, 'my-lib', { preserveMatchingDependencyRanges: true });

        await depActions.updateProjectVersion(tree, '1.5.0');
        await appActions.updateProjectDependencies(tree, graph, { dependency: '1.5.0' });

        expect(tree.read('packages/dependency/Cargo.toml', 'utf-8')).toBe(depManifest.replace('1.0.0', '1.5.0'));
        expect(tree.read('Cargo.toml', 'utf-8')).toBe(rootManifest);

        await depActions.updateProjectVersion(tree, '2.0.0');

        await expect(appActions.updateProjectDependencies(tree, graph, { dependency: '2.0.0' })).rejects.toThrow(/preserveMatchingDependencyRanges.*outside the current range/u);
    });
});

describe('package versions', () => {
    const propTree = written({ 'Cargo.toml': '[workspace]\nmembers = ["packages/*"]\n', [MANIFEST]: '# kept\n[package]\nname = "my-lib"\nversion = "1.0.0"\n\n[dependencies]\nserde = "1.0.0"\n' });
    const initialized = actioned(propTree);

    effect.prop(
        'writes any version, prerelease included, into package table only and reads that version back',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]), prerelease: Arbitrary.array(Arbitrary.schema(Schema.String.check(Schema.isPattern(/^[a-z][a-z\d]{0,7}$/u))), { maxLength: 2 }) },
        Effect.fnUntraced(function* ({ parts, prerelease }) {
            const version = [parts.join('.'), ...(prerelease.length === 0 ? [] : [prerelease.join('.')])].join('-');
            propTree.write(MANIFEST, '# kept\n[package]\nname = "my-lib"\nversion = "1.0.0"\n\n[dependencies]\nserde = "1.0.0"\n');
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, version));

            assert.deepStrictEqual([propTree.read(MANIFEST, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [`# kept\n[package]\nname = "my-lib"\nversion = "${version}"\n\n[dependencies]\nserde = "1.0.0"\n`, { manifestPath: MANIFEST, currentVersion: version }]);
        }),
        { arbitrary: { seed: 42_008 } },
    );

    test('reads the version a crate inherits from the workspace manifest, and refuses an independent release group for it', async () => {
        const tree = written({ 'Cargo.toml': '[workspace]\nmembers = ["packages/*"]\n\n[workspace.package]\nversion = "3.2.1"\n', [MANIFEST]: '[package]\nname = "my-lib"\nversion.workspace = true\n' });
        const actions = await actioned(tree);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ manifestPath: 'Cargo.toml', currentVersion: '3.2.1' });
        await expect(actions.validate(tree)).rejects.toThrow(`${MANIFEST}: version inherited from Cargo.toml, my-lib needs a fixed release group, crates is independent`);
    });
});

describe('lock refresh', () => {
    test('brings Cargo.lock in line with updated manifests via updateLocks', async ({ workspace }) => {
        workspace.write({ 'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["packages/*"]\n', [MANIFEST]: '[package]\nname = "my-lib"\nversion = "1.0.0"\nedition = "2024"\n', 'packages/my-lib/src/lib.rs': '' });
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        workspace.write({ [MANIFEST]: '[package]\nname = "my-lib"\nversion = "1.1.0"\nedition = "2024"\n' });

        const result = await afterAllProjectsVersioned(workspace.root, { dryRun: false, verbose: false, rootVersionActionsOptions: {} });

        expect(result).toStrictEqual({ changedFiles: ['Cargo.lock'], deletedFiles: [] });
        expect(readFileSync(join(workspace.root, 'Cargo.lock'), 'utf-8')).toContain('name = "my-lib"\nversion = "1.1.0"');
    });
});
