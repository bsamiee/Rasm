import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { effect } from '@effect/vitest';
import type { ProjectGraph, Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import ChromeVersionActions from '@rasm/nx-chrome/version-actions';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Formatter, Record, Schema } from 'effect';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const LISTING = { category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, data: [] };
const GRAPH: ProjectGraph = {
    nodes: {
        clipper: {
            name: 'clipper',
            type: 'app',
            data: { root: 'clipper', release: { version: { versionActions: '@rasm/nx-chrome/version-actions' } } },
        },
    },
    dependencies: {},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifestText = (version: string, versionName?: string) => `${Formatter.formatJson({ manifest_version: 3, name: 'Clipper', version, key: 'dGVzdA==', ...(versionName !== undefined && { version_name: versionName }) }, { space: 4 })}\n`;

const revision = (state: string, crxVersion: string) => ({ state, distributionChannels: [{ crxVersion }] });

const StoredManifest = Schema.fromJsonString(Schema.Struct({ version: Schema.String, version_name: Schema.optionalKey(Schema.String) }));

const inMemory = Effect.fnUntraced(function* (files: Record.ReadonlyRecord<string, string>) {
    const tree: Tree = createTreeWithEmptyWorkspace();
    Record.toEntries(files).forEach(([path, text]) => tree.write(path, text));
    const actions = yield* Effect.promise(() => Workspace.versionActions(ChromeVersionActions, { tree, graph: GRAPH, project: 'clipper' }));
    return { actions, tree };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend(
    'versioned',
    ({}) =>
        (files: Record.ReadonlyRecord<string, string>) =>
            Effect.runPromise(inMemory(files)),
);

describe('@rasm/nx-chrome version actions', () => {
    effect.prop(
        'rewrites stable major.minor.patch versions preserving formatting and reading back the exact version',
        { parts: Schema.Tuple([Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 })), Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 })), Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 }))]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const file = 'clipper/manifest.json';
            const { actions, tree } = yield* inMemory({ [file]: manifestText('1.0.0') });

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(file, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifestText(version), { currentVersion: version, manifestPath: file }]);
        }),
    );

    test('writes strictly increasing integer version and version_name across prereleases, removing version_name on final release', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const { actions, tree } = await versioned({ [file]: manifestText('0.1.0') });
        const steps = [
            { next: '0.2.0-alpha.0', chromeVersion: '0.1.0.1', versionName: '0.2.0-alpha.0' },
            { next: '0.2.0-alpha.1', chromeVersion: '0.1.0.2', versionName: '0.2.0-alpha.1' },
            { next: '0.2.0-rc.0', chromeVersion: '0.1.0.3', versionName: '0.2.0-rc.0' },
            { next: '0.2.0', chromeVersion: '0.2.0', versionName: undefined },
            { next: '0.2.1', chromeVersion: '0.2.1', versionName: undefined },
        ] as const;

        const observed = await steps.reduce(async (prior, { next }) => {
            const held = await prior;
            await actions.updateProjectVersion(tree, next);
            const parsed = await Schema.decodePromise(StoredManifest)(tree.read(file, 'utf-8') ?? '{}');
            const found = await actions.readCurrentVersionFromSourceManifest(tree);
            return [...held, { read: found?.currentVersion, version: parsed.version, versionName: parsed.version_name }];
        }, Promise.resolve<readonly object[]>([]));

        expect(observed).toStrictEqual(steps.map(({ next, chromeVersion, versionName }) => ({ read: next, version: chromeVersion, versionName })));
    });

    test.for(['1.1.0+build.1', '70000.0.0'])('refuses invalid Chrome SemVer %s without modifying the manifest', async (invalid, { versioned }) => {
        const file = 'clipper/manifest.json';
        const initial = manifestText('1.0.0');
        const { actions, tree } = await versioned({ [file]: initial });

        await expect(actions.updateProjectVersion(tree, invalid)).rejects.toThrow(`not ${invalid}`);
        expect(tree.read(file, 'utf-8')).toBe(initial);
    });

    test('refuses to version a manifest whose version a duplicate key shadows, writing nothing', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const input = '{ "manifest_version": 3, "name": "Clipper", "version": "1.0.0", "version": "5.5.5" }';
        const { actions, tree } = await versioned({ [file]: input });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${file} writing 1.1.0 refused 5.5.5`);
        expect(tree.read(file, 'utf-8')).toBe(input);
    });

    test('reads live crxVersion from :fetchStatus and matches prerelease version_name to local integer version', async ({ versioned }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        const answers = new Map([[`https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}:fetchStatus Bearer access-9`, Response.json({ publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') })]]);
        vi.stubGlobal('fetch', (input: string | URL | Request, init?: RequestInit) => {
            const request = new Request(input, init);
            return Promise.resolve(answers.get(`${request.url} ${request.headers.get('authorization')}`)?.clone() ?? Response.json({ error: 'unexpected' }, { status: 404 }));
        });
        const { actions, tree } = await versioned({
            'clipper/manifest.json': manifestText('0.1.0.1', '0.2.0-beta.0'),
            'clipper/store.json': Formatter.formatJson({ item: ITEM, ...LISTING }),
        });

        const result = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(result?.currentVersion).toBe('0.2.0-beta.0');
    });

    test('returns null currentVersion from registry when store.json is absent or lacks an item ID', async ({ versioned }) => {
        const withoutStore = await versioned({ 'clipper/manifest.json': manifestText('1.0.0') });
        const withoutItem = await versioned({
            'clipper/manifest.json': manifestText('1.0.0'),
            'clipper/store.json': Formatter.formatJson(LISTING),
        });

        const missingStore = await withoutStore.actions.readCurrentVersionFromRegistry(withoutStore.tree, {});
        const missingItem = await withoutItem.actions.readCurrentVersionFromRegistry(withoutItem.tree, {});

        expect([missingStore?.currentVersion, missingItem?.currentVersion]).toStrictEqual([null, null]);
    });

    test('refuses a corrupt archive when reading registry status for a release file', async ({ workspace }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        workspace.write({
            'clipper/manifest.json': manifestText('1.0.0'),
            'clipper/store.json': Formatter.formatJson({ item: ITEM, ...LISTING }),
            'out/manifest.json': '{ "manifest_version": 3, "version":',
        });
        execFileSync(...workspace.spawned('zip', ['--quiet', 'clipper.zip', 'manifest.json'], { cwd: join(workspace.root, 'out') }));
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(ChromeVersionActions, { tree, graph: GRAPH, project: 'clipper' });

        await expect(actions.readCurrentVersionFromRegistry(tree, { file: 'out/clipper.zip' })).rejects.toThrow(/clipper\.zip\/manifest\.json undecodable/u);
    });

    test('preserves horizontal indentation when manifest.json starts with a leading blank line', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const { actions, tree } = await versioned({ [file]: `\n${manifestText('0.1.0')}` });

        await actions.updateProjectVersion(tree, '0.2.0-alpha.0');

        expect(tree.read(file, 'utf-8')).toBe(`\n${manifestText('0.1.0.1', '0.2.0-alpha.0')}`);
    });
});
