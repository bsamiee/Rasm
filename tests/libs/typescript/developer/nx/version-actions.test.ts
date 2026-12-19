import { join } from 'node:path';
import { execPath } from 'node:process';
import { FsTree } from '@nx/devkit/internal';
import { Runtime } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const manifestActions = versionActions({
    options: Schema.Struct({ file: Schema.optionalKey(Schema.NonEmptyString) }),
    manifests: (_actions, { file }) => (file === undefined ? ['first.json', 'second.json'] : [file]),
    decode: ({ text }) => Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ version: Schema.NonEmptyString })))(text),
});
const writeVersion = ({ text }: { readonly text: string }, next: string) => Effect.succeed(text.replace(/(?<="version": ")[^"]+/v, next));
const JsonActions = manifestActions({ readVersion: ({ manifest }) => Effect.succeed(manifest.version), writeVersion });

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it.extend('opened', ({ workspace }) => async (files: Readonly<Record<string, string>>, { Actions = JsonActions, versionActionsOptions = {} }: { readonly Actions?: versionActions['Class']; readonly versionActionsOptions?: Record<string, unknown> } = {}) => {
    const tree = new FsTree(workspace.write(files).root, false);
    const graph = { nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions } } } } }, dependencies: {} };
    return { tree, actions: await Workspace.versionActions(Actions, { tree, graph, project: 'pkg' }) };
});

describe(versionActions.updateLocks, () => {
    test.for([
        { case: 'a release', options: { dryRun: false }, changed: ['a/tool.lock'], lock: 'v2' },
        { case: 'a dry run', options: { dryRun: true }, changed: [], lock: 'v1' },
        { case: 'a release skipping lockfiles', options: { dryRun: false, rootVersionActionsOptions: { skipLockFileUpdate: true } }, changed: [], lock: 'v1' },
    ])('reports $changed after $case', async ({ options, changed, lock }, { workspace }) => {
        workspace.write({ 'nx.json': '{}', 'a/tool.lock': 'v1', 'b/tool.lock': 'v2', 'lock.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync('tool.lock', 'v2');\n" });

        const updated = await versionActions.updateLocks('tool.lock', [execPath, join(workspace.root, 'lock.mjs')])(workspace.root, options);

        expect([updated, new FsTree(workspace.root, false).read('a/tool.lock', 'utf-8')]).toStrictEqual([{ changedFiles: changed, deletedFiles: [] }, lock]);
    });
});

describe(versionActions, () => {
    test.for([
        { case: 'the first manifest', files: { 'pkg/first.json': '{ "version": "1.0.0" }', 'pkg/second.json': '{ "version": "2.0.0" }' }, stated: {}, source: { currentVersion: '1.0.0', manifestPath: 'pkg/first.json' } },
        { case: 'the next manifest where the first is absent', files: { 'pkg/second.json': '{ "version": "2.0.0" }' }, stated: {}, source: { currentVersion: '2.0.0', manifestPath: 'pkg/second.json' } },
        { case: 'the manifest its options name', files: { 'pkg/first.json': '{ "version": "1.0.0" }', 'pkg/third.json': '{ "version": "3.0.0" }' }, stated: { versionActionsOptions: { file: 'third.json' } }, source: { currentVersion: '3.0.0', manifestPath: 'pkg/third.json' } },
        { case: 'no manifest where it states no version reader', files: { 'pkg/first.json': '{ "version": "1.0.0" }' }, stated: { Actions: manifestActions({ writeVersion }) }, source: null },
    ])('reads the current version from $case', async ({ files, stated, source }, { opened }) => {
        const { tree, actions } = await opened(files, stated);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual(source);
    });

    test('refuses to read a version where every manifest is absent, naming the file it expected', async ({ opened }) => {
        const { tree, actions } = await opened({});

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow('pkg/first.json');
    });

    test('refuses options their schema rejects, naming the option', async ({ opened }) => {
        await expect(opened({ 'pkg/first.json': '{ "version": "1.0.0" }' }, { versionActionsOptions: { file: 3 } })).rejects.toThrow(/at \["file"\]/v);
    });

    test('writes the new version once, keeping the rest of the manifest', async ({ opened }) => {
        const { tree, actions } = await opened({ 'pkg/first.json': '{\n\t"name": "pkg",\n\t"version": "1.0.0",\n\t"protocol": "1.0.0"\n}\n', 'pkg/second.json': '{ "version": "9.0.0" }' });

        const written = await actions.updateProjectVersion(tree, '1.2.0');
        const repeated = await actions.updateProjectVersion(tree, '1.2.0');

        expect([written.length, repeated, tree.listChanges().map(({ path }) => path), tree.read('pkg/first.json', 'utf-8'), tree.read('pkg/second.json', 'utf-8')]).toStrictEqual([1, [], ['pkg/first.json'], '{\n\t"name": "pkg",\n\t"version": "1.2.0",\n\t"protocol": "1.0.0"\n}\n', '{ "version": "9.0.0" }']);
    });

    test('writes nothing where a repeated key keeps the old version in force', async ({ opened }) => {
        const { tree, actions } = await opened({ 'pkg/first.json': '{ "version": "1.0.0", "version": "1.0.0" }' });

        await expect(actions.updateProjectVersion(tree, '2.0.0')).rejects.toMatchObject({ reason: { _tag: 'Mismatch', field: 'version', expected: '2.0.0', actual: '1.0.0' } });
        expect(tree.listChanges()).toStrictEqual([]);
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

describe('versionActions.requireStableSemver', () => {
    test('accepts a release version', async () => {
        await expect(Runtime(versionActions.requireStableSemver('1.2.3', 'manifest.json'))).resolves.toBe('1.2.3');
    });

    test.for(['1.2.3-beta.1', '1.2.3+build.5', '1.2', 'v1.2.3', ''])('refuses %j', async (version) => {
        await expect(Runtime(versionActions.requireStableSemver(version, 'manifest.json'))).rejects.toMatchObject({ reason: { _tag: 'Mismatch', field: 'version', actual: version } });
    });
});

describe('versionActions.preservedDependencyCollections', () => {
    test.for([
        { setting: false, preserved: [] },
        { setting: ['dependencies'] as const, preserved: ['dependencies'] },
        { setting: true, preserved: ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] },
        { setting: undefined, preserved: ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] },
    ])('preserves $preserved for $setting', ({ setting, preserved }) => {
        expect(versionActions.preservedDependencyCollections(setting)).toStrictEqual(new Set(preserved));
    });
});
