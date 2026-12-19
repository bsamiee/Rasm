import { readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { assert, effect } from '@effect/vitest';
import { DependencyType, type NxJsonConfiguration, type ProjectGraph, type Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import rust from '@rasm/nx-rust';
import RustVersionActions, { afterAllProjectsVersioned } from '@rasm/nx-rust/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Arbitrary, Effect, Formatter, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n';
const crate = (name: string, version = '1.0.0') => {
    const root = posix.join('crates', name);
    return { name, root, path: posix.join(root, 'Cargo.toml'), text: `[package]\nname = "${name}"\nversion = "${version}"\nedition = "2024"\n` };
};
const app = crate('app');
const kit = crate('kit');
const GRAPH: ProjectGraph = { nodes: Record.fromIterableWith([app, kit], ({ name, root }) => [name, { name, type: 'lib', data: { root, release: { version: { versionActionsOptions: { workspace: 'Cargo.toml' } } } } }]), dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const written = (files: Readonly<Record<string, string>>) => {
    const tree = createTreeWithEmptyWorkspace();
    Record.toEntries({ 'Cargo.toml': WORKSPACE, [kit.path]: kit.text, ...files }).forEach(([file, text]) => tree.write(file, text));
    return tree;
};

const actionsOf = (tree: Tree, project: string, preserveMatchingDependencyRanges?: NonNullable<NonNullable<NxJsonConfiguration['release']>['version']>['preserveMatchingDependencyRanges']) =>
    Workspace.versionActions(RustVersionActions, { tree, graph: GRAPH, project, release: { projects: ['app', 'kit'], projectsRelationship: 'independent', ...(preserveMatchingDependencyRanges !== undefined && { version: { preserveMatchingDependencyRanges } }) } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('dependency requirements', () => {
    const tree = written({ [app.path]: app.text });
    const initialized = actionsOf(tree, 'app', false);

    effect.prop(
        'moves the version literal of each requirement on the released crate and no other byte, whatever its spacing and comments',
        { padding: Schema.Literals([' ', '  ', '    ']), comment: Schema.Union([Schema.Literal(''), Schema.String.check(Schema.isPattern(/^ # [ a-z]{0,12}$/v))]) },
        Effect.fnUntraced(function* ({ padding, comment }) {
            const requiring = (version: string) =>
                [
                    `${app.text}\n[dependencies]`,
                    `kit${padding}= { path = "../kit", version = "${version}" }${comment}`,
                    `renamed${padding}= { package = "kit", path = "../kit", version = "${version}" }`,
                    `serde${padding}= "1.0.0"${comment}\n`,
                    `[dev-dependencies.tabled]\npackage = "kit"\npath    = "../kit"\nversion = "${version}"\n`,
                    `[target.'cfg(unix)'.build-dependencies]\nkit${padding}= { path = "../kit", version = "${version}" }\n`,
                ].join('\n');
            tree.write(app.path, requiring('1.0.0'));
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectDependencies(tree, GRAPH, { kit: '2.0.0' }));

            assert.strictEqual(tree.read(app.path, 'utf-8'), requiring('2.0.0'));
        }),
        { arbitrary: { size: 15, seed: 42_007 } },
    );

    test('moves the one workspace row an inherited, renamed requirement selects, and names its release dependency and range', async ({ workspace }) => {
        const sharing = (version: string) => `${WORKSPACE}\n[workspace.dependencies]\nunused = { package = "kit", path = "crates/kit", version = "~1.0.0" }\nchosen = { package = "kit", path = "crates/kit", version = "${version}" }\n`;
        const member = `${app.text}\n[package.metadata.nx]\nimplicitDependencies = ["unrelated"]\n\n[target.'cfg(unix)'.dependencies]\nchosen.workspace = true\n`;
        const unrelated = crate('unrelated');
        const manifests = { 'Cargo.toml': sharing('^1.0.0'), [app.path]: member, [unrelated.path]: unrelated.text };
        const graph = await workspace.write({ ...manifests, [kit.path]: kit.text, 'crates/app/src/lib.rs': '', 'crates/kit/src/lib.rs': '', 'crates/unrelated/src/lib.rs': '' }).graph(rust);
        const inherited = written(manifests);
        const actions = await actionsOf(inherited, 'app', false);

        const dependencies = await actions.readDependencies(inherited, graph);
        const current = await actions.readCurrentVersionOfDependency(inherited, graph, 'kit');
        await actions.updateProjectDependencies(inherited, graph, { kit: '^2.0.0' });

        expect(dependencies.map(({ target, type }) => [target, type])).toStrictEqual([['kit', DependencyType.implicit]]);
        expect(current).toStrictEqual({ currentVersion: '^1.0.0', dependencyCollection: 'target.cfg(unix).dependencies' });
        expect([inherited.read(app.path, 'utf-8'), inherited.read('Cargo.toml', 'utf-8')]).toStrictEqual([member, sharing('^2.0.0')]);
    });
});

describe('preserveMatchingDependencyRanges', () => {
    const requiring = ({ bare = '1.0.0', exact = '=1.0.0', optional = '1.0.0' }) =>
        `${app.text}\n[dependencies]\nbare = { package = "kit", path = "../kit", version = "${bare}" }\nexact = { package = "kit", path = "../kit", version = "${exact}" }\noptional = { package = "kit", path = "../kit", version = "${optional}", optional = true }\n\n[dev-dependencies]\nshared.workspace = true\n`;
    const sharing = `${WORKSPACE}\n[workspace.dependencies]\nshared = { package = "kit", path = "crates/kit", version = "^1.0.0" }\n`;

    test.for([
        { scope: 'every table', preserved: true, moved: { exact: '1.5.0' } },
        { scope: 'the tables it lists', preserved: ['dependencies' as const, 'devDependencies' as const], moved: { exact: '1.5.0', optional: '1.5.0' } },
    ])('keeps each range of $scope that holds the new version, rewrites the rest, and refuses a version no kept range holds', async ({ preserved, moved }) => {
        const tree = written({ 'Cargo.toml': sharing, [app.path]: requiring({}) });
        const actions = await actionsOf(tree, 'app', preserved);

        await actions.updateProjectDependencies(tree, GRAPH, { kit: '1.5.0' });

        expect([tree.read(app.path, 'utf-8'), tree.read('Cargo.toml', 'utf-8')]).toStrictEqual([requiring(moved), sharing]);
        await expect(actions.updateProjectDependencies(tree, GRAPH, { kit: '2.0.0' })).rejects.toThrow(/"2\.0\.0" is outside the current range "1\.0\.0"/v);
    });

    test('still refuses an inherited range once the crate it names has moved its own version', async () => {
        const tree = written({ 'Cargo.toml': sharing, [app.path]: `${app.text}\n[dependencies]\nshared.workspace = true\n` });
        const [dependency, dependent] = await Promise.all([actionsOf(tree, kit.name, true), actionsOf(tree, app.name, true)]);

        await dependency.updateProjectVersion(tree, '2.0.0');

        expect([tree.read(kit.path, 'utf-8'), tree.read('Cargo.toml', 'utf-8')]).toStrictEqual([crate(kit.name, '2.0.0').text, sharing]);
        await expect(dependent.updateProjectDependencies(tree, GRAPH, { kit: '2.0.0' })).rejects.toThrow(/"2\.0\.0" is outside the current range "\^1\.0\.0"/v);
    });
});

describe('package version', () => {
    const stating = (version: string) => `# kept\n[package]\nname = "app"\nversion = "${version}"\n\n[dependencies]\nserde = "1.0.0"\n`;
    const tree = written({ [app.path]: stating('1.0.0') });
    const initialized = actionsOf(tree, 'app');

    effect.prop(
        'writes any version, prerelease included, into the package table only and reads that version back',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]), prerelease: Arbitrary.array(Arbitrary.schema(Schema.String.check(Schema.isPattern(/^[a-z][\da-z]{0,7}$/v))), { maxLength: 2 }) },
        Effect.fnUntraced(function* ({ parts, prerelease }) {
            const version = [parts.join('.'), ...(prerelease.length === 0 ? [] : [prerelease.join('.')])].join('-');
            tree.write(app.path, stating('1.0.0'));
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(app.path, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [stating(version), { manifestPath: app.path, currentVersion: version }]);
        }),
        { arbitrary: { seed: 42_008 } },
    );

    test('reads the version a crate inherits from the workspace manifest, and refuses an independent release group for it', async () => {
        const inheriting = written({ 'Cargo.toml': `${WORKSPACE}\n[workspace.package]\nversion = "3.2.1"\n`, [app.path]: '[package]\nname = "app"\nversion.workspace = true\n' });
        const actions = await actionsOf(inheriting, 'app');

        await expect(actions.readCurrentVersionFromSourceManifest(inheriting)).resolves.toStrictEqual({ manifestPath: 'Cargo.toml', currentVersion: '3.2.1' });
        await expect(actions.validate(inheriting)).rejects.toThrow(/version inherited from Cargo\.toml, app needs a fixed release group/v);
    });
});

describe('sparse index', () => {
    const rows = [
        { vers: '0.9.0', yanked: false },
        { vers: '0.10.0', yanked: false },
        { vers: '0.11.0', yanked: true },
    ];
    const index = rows.map((row) => `${Formatter.formatJson({ name: 'app', ...row })}\n`).join('');

    test.for([
        { name: 'a', path: '1/a' },
        { name: 'ab', path: '2/ab' },
        { name: 'Abc', path: '3/a/abc' },
        { name: 'Serde-Json', path: 'se/rd/serde-json' },
    ])('reads the newest version of $name that is not yanked at $path', async ({ name, path }) => {
        const tree = written({ [app.path]: crate(name).text });
        const requested = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(index));
        const actions = await actionsOf(tree, 'app');

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toMatchObject({ currentVersion: '0.10.0' });
        expect(requested.mock.calls.map(([input, init]) => new Request(input, init).url)).toStrictEqual([`https://index.crates.io/${path}`]);
    });

    test.for([{ status: 404 }, { status: 410 }, { status: 451 }])('reads no version where the index answers $status', async ({ status }) => {
        const tree = written({ [app.path]: app.text });
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(null, { status }));
        const actions = await actionsOf(tree, 'app');

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
    });

    test('fails where the index answers 503, which says nothing of the version', async () => {
        const tree = written({ [app.path]: app.text });
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(null, { status: 503 }));
        const actions = await actionsOf(tree, 'app');

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).rejects.toThrow(/503/v);
    });
});

describe('lock', () => {
    test('brings Cargo.lock in line with the versions the manifests moved to', async ({ workspace, crates, cargo }) => {
        crates({ app: { files: { 'src/lib.rs': '' } } });
        cargo('generate-lockfile');
        workspace.write({ [app.path]: crate(app.name, '1.1.0').text });

        const result = await afterAllProjectsVersioned(workspace.root, { dryRun: false, verbose: false, rootVersionActionsOptions: {} });

        expect(result).toStrictEqual({ changedFiles: ['Cargo.lock'], deletedFiles: [] });
        expect(readFileSync(join(workspace.root, 'Cargo.lock'), 'utf-8')).toContain('name = "app"\nversion = "1.1.0"');
    });
});
