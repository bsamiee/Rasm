import { FsTree } from '@nx/devkit/internal';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Cause, Effect, Option, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ version: Schema.NonEmptyString, needs: Schema.optionalKey(Schema.Record(Schema.String, Schema.NullOr(Schema.String))) }));
const Options = Schema.Struct({ file: Schema.optionalKey(Schema.NonEmptyString) });

// --- [FIXTURES] ------------------------------------------------------------------------

const manifests = ({ file }: typeof Options.Type) => (file === undefined ? ['first.json', 'second.json'] : [file]);
const readVersion = ({ manifest }: { readonly manifest: typeof Manifest.Type }) => manifest.version;
const writeVersion = ({ text }: { readonly text: string }, next: string) => text.replace(/(?<="version": ")[^"]+/v, next);

const manifestActions = versionActions({ options: Options, manifests, manifest: Manifest });
const JsonActions = manifestActions({ readVersion, writeVersion });

const test = Workspace.it.extend(
    'opened',
    ({ workspace }) =>
        async (
            files: Readonly<Record<string, string>>,
            { Actions = JsonActions, versionActionsOptions = {}, preserveMatchingDependencyRanges }: { readonly Actions?: typeof JsonActions; readonly versionActionsOptions?: Record<string, unknown>; readonly preserveMatchingDependencyRanges?: boolean | 'dependencies'[] } = {},
        ) => {
            const tree = new FsTree(workspace.write(files).root, false);
            const edges = Object.entries({ static: ['stated', 'open'], implicit: ['open', 'packed', 'other'] }).flatMap(([type, targets]) => targets.map((target) => ({ source: 'pkg', target, type })));
            const nodes = { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions } } } }, ...Object.fromEntries(edges.map(({ target }) => [target, { name: target, type: 'lib' as const, data: { root: target } }])) };
            const graph = { nodes, dependencies: { pkg: edges } };
            const release = { projects: ['pkg'], projectsRelationship: 'independent' as const, version: { ...(preserveMatchingDependencyRanges !== undefined && { preserveMatchingDependencyRanges }) } };
            return { tree, graph, actions: await Workspace.versionActions(Actions, { tree, graph, project: 'pkg', release }) };
        },
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('source version', () => {
    test.for([
        { case: 'the first manifest', files: { 'pkg/first.json': '{ "version": "1.0.0" }', 'pkg/second.json': '{ "version": "2.0.0" }' }, input: {}, source: { currentVersion: '1.0.0', manifestPath: 'pkg/first.json' } },
        { case: 'the next manifest where the first is absent', files: { 'pkg/second.json': '{ "version": "2.0.0" }' }, input: {}, source: { currentVersion: '2.0.0', manifestPath: 'pkg/second.json' } },
        { case: 'the manifest its options name', files: { 'pkg/first.json': '{ "version": "1.0.0" }', 'pkg/third.json': '{ "version": "3.0.0" }' }, input: { versionActionsOptions: { file: 'third.json' } }, source: { currentVersion: '3.0.0', manifestPath: 'pkg/third.json' } },
        { case: 'the file its reader names', files: { 'pkg/first.json': '{ "version": "1.0.0" }' }, input: { Actions: manifestActions({ readVersion: () => ({ currentVersion: '4.0.0', manifestPath: 'shared.json' }) }) }, source: { currentVersion: '4.0.0', manifestPath: 'shared.json' } },
        { case: 'no manifest where it states no version reader', files: { 'pkg/first.json': '{ "version": "1.0.0" }' }, input: { Actions: manifestActions({ writeVersion }) }, source: null },
    ])('comes from $case', async ({ files, input, source }, { opened }) => {
        const { tree, actions } = await opened(files, input);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual(source);
    });

    test.for([
        { case: 'is absent', files: {}, refusal: 'pkg/first.json does not exist' },
        { case: 'states no version', files: { 'pkg/first.json': '{}' }, refusal: /^pkg\/first\.json: undecodable/v },
    ])('is refused where every manifest $case, naming the file', async ({ files, refusal }, { opened }) => {
        const { tree, actions } = await opened(files);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(refusal);
    });
});

describe('registry version', () => {
    test.for([
        { versions: ['1.9.0', '1.10.0', '1.10.0-rc.1'], latest: '1.10.0' },
        { versions: ['nightly', '1.0.0-rc.1', '01.2.3'], latest: '1.0.0-rc.1' },
        { versions: ['nightly'], latest: null },
        { versions: [], latest: null },
    ])('is $latest of $versions', async ({ versions, latest }, { opened }) => {
        const { tree, actions } = await opened({}, { Actions: manifestActions({ readRegistry: () => ({ versions, logText: 'a registry' }) }) });

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toStrictEqual({ currentVersion: latest, logText: 'a registry' });
    });
});

describe('new version', () => {
    test('is written once, keeping the rest of the manifest', async ({ opened }) => {
        const { tree, actions } = await opened({ 'pkg/first.json': '{\n\t"name": "pkg",\n\t"version": "1.0.0",\n\t"protocol": "1.0.0"\n}\n', 'pkg/second.json': '{ "version": "9.0.0" }' });

        const updates = await actions.updateProjectVersion(tree, '1.2.0');
        const repeated = await actions.updateProjectVersion(tree, '1.2.0');

        expect([updates.length, repeated, tree.listChanges().map(({ path }) => path), tree.read('pkg/first.json', 'utf-8'), tree.read('pkg/second.json', 'utf-8')]).toStrictEqual([1, [], ['pkg/first.json'], '{\n\t"name": "pkg",\n\t"version": "1.2.0",\n\t"protocol": "1.0.0"\n}\n', '{ "version": "9.0.0" }']);
    });

    test('reaches every other file its actions name', async ({ opened }) => {
        const { tree, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0" }' }, { Actions: manifestActions({ readVersion, writeVersion, updateVersion: (_, version) => [{ file: 'shared.json', text: version }] }) });

        await expect(actions.updateProjectVersion(tree, '1.2.0')).resolves.toStrictEqual(['Updated pkg/first.json', 'Updated shared.json']);
        expect(tree.read('shared.json', 'utf-8')).toBe('1.2.0');
    });

    test('states the tag its release will get, by the pattern of its group', async ({ opened }) => {
        const Actions = manifestActions({ readVersion, writeVersion, updateVersion: ({ tag }, version) => [{ file: 'ref.txt', text: tag(version) }] });
        const { tree, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0" }' }, { Actions });
        await actions.updateProjectVersion(tree, '1.2.0');

        expect(tree.read('ref.txt', 'utf-8')).toBe('pkg@1.2.0');
    });

    test.for([
        { case: 'a repeated key keeps the old version in force', Actions: JsonActions },
        { case: 'an edit of its own file leaves the old version', Actions: manifestActions({ readVersion, updateVersion: ({ file }) => [{ file, text: '{ "version": "1.0.0", "edited": true }' }] }) },
    ])('writes nothing where $case', async ({ Actions }, { opened }) => {
        const { tree, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0", "version": "1.0.0" }' }, { Actions });

        await expect(actions.updateProjectVersion(tree, '2.0.0')).rejects.toMatchObject({ reason: { _tag: 'Mismatch', field: 'version', expected: '2.0.0', actual: '1.0.0' } });
        expect(tree.listChanges()).toStrictEqual([]);
    });

    test.for([
        { version: '1.2.3', isRefused: false },
        { version: '1.2.3-beta.1', isRefused: true },
        { version: '1.2.3+build.5', isRefused: true },
        { version: '1.2', isRefused: true },
        { version: 'v1.2.3', isRefused: true },
    ])('$version is refused by a manifest of stable versions: $isRefused', async ({ version, isRefused }, { opened }) => {
        const Actions = versionActions({ options: Options, manifests, manifest: Manifest, stable: true })({ writeVersion });
        const { tree, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0" }' }, { Actions });

        const failure = await actions
            .updateProjectVersion(tree, version)
            .then(() => undefined)
            .catch((error: unknown) => error);

        expect([failure, tree.listChanges().length]).toStrictEqual(isRefused ? [expect.objectContaining({ reason: { _tag: 'Mismatch', field: 'version', expected: 'major.minor.patch', actual: version } }), 0] : [undefined, 1]);
    });

    test.for([
        { reason: 'DEPENDENCY_WAS_BUMPED', current: '1.0.0-beta.1', next: '1.0.0-beta.2' },
        { reason: 'DEPENDENCY_ACROSS_GROUPS_WAS_BUMPED', current: '1.0.0-beta.1', next: '1.0.0-beta.2' },
        { reason: 'OTHER_PROJECT_IN_FIXED_GROUP_WAS_BUMPED_DUE_TO_DEPENDENCY', current: '1.0.0-beta.1', next: '1.0.0-beta.2' },
        { reason: 'DEPENDENCY_WAS_BUMPED', current: '1.0.0', next: '1.0.1' },
        { reason: 'USER_SPECIFIER', current: '1.0.0-beta.1', next: '1.0.0' },
    ])('moves $current to $next on a patch for $reason', async ({ reason, current, next }, { opened }) => {
        const { actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0" }' });

        await expect(actions.calculateNewVersion(current, 'patch', reason, {}, '')).resolves.toHaveProperty('newVersion', next);
    });
});

describe('dependencies', () => {
    const readDependency: Parameters<typeof manifestActions>[0]['readDependency'] = ({ read }, _graph, name) => Effect.map(read(), ({ manifest: { needs = {} } }) => Option.map(Option.fromUndefinedOr(needs[name]), (range) => ({ currentVersion: range, dependencyCollection: 'needs' })));

    test.for([
        { source: 'the graph', Actions: JsonActions },
        { source: 'the manifest', Actions: manifestActions({ readDependency }) },
    ])('include packed projects once alongside dependencies from $source', async ({ Actions }, { opened }) => {
        const { tree, graph, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0", "needs": { "stated": "^1.0.0", "open": null } }' }, { Actions, versionActionsOptions: { packs: ['open', 'packed'] } });

        await expect(actions.readDependencies(tree, graph)).resolves.toStrictEqual([
            { source: 'pkg', target: 'stated', type: 'static' },
            { source: 'pkg', target: 'open', type: 'static' },
            { source: 'pkg', target: 'packed', type: 'implicit' },
        ]);
        await expect(actions.readCurrentVersionOfDependency(tree, graph, 'packed')).resolves.toStrictEqual({ currentVersion: null, dependencyCollection: null });
    });

    test('are the graph edges its manifest states, with the range of each', async ({ opened }) => {
        const { tree, graph, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0", "needs": { "stated": "^1.0.0" } }' }, { Actions: manifestActions({ readDependency }) });

        await expect(actions.readDependencies(tree, graph)).resolves.toStrictEqual([{ source: 'pkg', target: 'stated', type: 'static' }]);
        await expect(Promise.all(['stated', 'other'].map((name) => actions.readCurrentVersionOfDependency(tree, graph, name)))).resolves.toStrictEqual([
            { currentVersion: '^1.0.0', dependencyCollection: 'needs' },
            { currentVersion: null, dependencyCollection: null },
        ]);
    });

    test('answer from the graph, and a group is refused, where actions state no manifest', async ({ opened }) => {
        const Actions = versionActions({ options: Options, manifests: [], manifest: Manifest })({
            validate: ({ actions }) => Effect.fail(new Cause.IllegalArgumentError(`${actions.releaseGroup.name} takes no image`)),
            readDependency: (_, graph, name) => Option.map(Option.fromUndefinedOr(graph.nodes[name]), ({ data }) => ({ currentVersion: null, dependencyCollection: data.root })),
        });

        const { tree, graph, actions } = await opened({}, { Actions });

        await expect(actions.readCurrentVersionOfDependency(tree, graph, 'stated')).resolves.toStrictEqual({ currentVersion: null, dependencyCollection: 'stated' });
        await expect(actions.validate(tree)).rejects.toThrow(/takes no image$/v);
    });

    test.for([
        { setting: false, preserved: [] },
        { setting: Array.make('dependencies' as const), preserved: ['dependencies'] },
        { setting: true, preserved: ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] },
        { setting: undefined, preserved: ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] },
    ])('keep ranges of $preserved where preserveMatchingDependencyRanges is $setting', async ({ setting, preserved }, { opened }) => {
        const Actions = manifestActions({ updateDependencies: ({ file, preserved: sections }) => Effect.succeed([{ file, text: [...sections].join(' ') }]) });
        const { tree, graph, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0" }' }, { Actions, ...(setting !== undefined && { preserveMatchingDependencyRanges: setting }) });
        await actions.updateProjectDependencies(tree, graph, { stated: '2.0.0' });

        expect(tree.read('pkg/first.json', 'utf-8')).toBe(preserved.join(' '));
    });
});
