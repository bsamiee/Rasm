import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { effect } from '@effect/vitest';
import type { ProjectGraph, Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import ChromeVersionActions from '@rasm/nx-chrome/version-actions';
import { versionActions, it as workspaced } from '@rasm/testing/nx';
import { Effect, Schema } from 'effect';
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

const manifestText = (version: string, versionName?: string) =>
    versionName === undefined ? `{\n    "manifest_version": 3,\n    "name": "Clipper",\n    "version": "${version}",\n    "key": "dGVzdA=="\n}\n` : `{\n    "manifest_version": 3,\n    "name": "Clipper",\n    "version": "${version}",\n    "key": "dGVzdA==",\n    "version_name": "${versionName}"\n}\n`;

const revision = (state: string, crxVersion: string) => ({ state, distributionChannels: [{ crxVersion }] });

const StoredManifest = Schema.fromJsonString(Schema.Struct({ version: Schema.String, version_name: Schema.optionalKey(Schema.String) }));

const inMemory = Effect.fnUntraced(function* (files: Readonly<Record<string, string>>) {
    const tree: Tree = createTreeWithEmptyWorkspace();
    Object.entries(files).forEach(([path, text]) => tree.write(path, text));
    const actions = yield* Effect.promise(() => versionActions(ChromeVersionActions, tree, GRAPH, 'clipper'));
    return { actions, tree };
});

const applyVersionStep = Effect.fnUntraced(function* (actions: InstanceType<typeof ChromeVersionActions>, tree: Tree, file: string, next: string) {
    yield* Effect.promise(() => actions.updateProjectVersion(tree, next));
    const parsed = yield* Schema.decodeEffect(StoredManifest)(tree.read(file, 'utf-8') ?? '{}');
    const found = yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree));
    return { read: found?.currentVersion, version: parsed.version, versionName: parsed.version_name };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend(
    'versioned',
    ({}) =>
        (files: Readonly<Record<string, string>>) =>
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

    it('writes strictly increasing integer version and version_name across prereleases, removing version_name on final release', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const { actions, tree } = await versioned({ [file]: manifestText('0.1.0') });
        const steps = [
            { next: '0.2.0-alpha.0', chromeVersion: '0.1.0.1', versionName: '0.2.0-alpha.0' },
            { next: '0.2.0-alpha.1', chromeVersion: '0.1.0.2', versionName: '0.2.0-alpha.1' },
            { next: '0.2.0-rc.0', chromeVersion: '0.1.0.3', versionName: '0.2.0-rc.0' },
            { next: '0.2.0', chromeVersion: '0.2.0', versionName: undefined },
            { next: '0.2.1', chromeVersion: '0.2.1', versionName: undefined },
        ] as const;

        const observed = await Effect.runPromise(Effect.forEach(steps, ({ next }) => applyVersionStep(actions, tree, file, next)));

        expect(observed).toStrictEqual(steps.map(({ next, chromeVersion, versionName }) => ({ read: next, version: chromeVersion, versionName })));
    });

    it.for(['1.1.0+build.1', '70000.0.0'])('refuses invalid Chrome SemVer %s without modifying the manifest', async (invalid, { versioned }) => {
        const file = 'clipper/manifest.json';
        const initial = manifestText('1.0.0');
        const { actions, tree } = await versioned({ [file]: initial });

        await expect(actions.updateProjectVersion(tree, invalid)).rejects.toThrow(`not ${invalid}`);
        expect(tree.read(file, 'utf-8')).toBe(initial);
    });

    it('refuses to version a manifest whose version a duplicate key shadows, writing nothing', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const input = '{ "manifest_version": 3, "name": "Clipper", "version": "1.0.0", "version": "5.5.5" }';
        const { actions, tree } = await versioned({ [file]: input });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${file} states version 5.5.5 once 1.1.0 is written`);
        expect(tree.read(file, 'utf-8')).toBe(input);
    });

    it('reads live crxVersion from :fetchStatus and matches prerelease version_name to local integer version', async ({ versioned, onTestFinished }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const expectedUrl = `https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}:fetchStatus`;
        vi.stubGlobal('fetch', (input: string | URL | Request, init?: RequestInit) => {
            const request = new Request(input, init);
            if (request.url === expectedUrl && request.headers.get('authorization') === 'Bearer access-9') {
                return Promise.resolve(
                    Response.json({
                        publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'),
                        submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1'),
                    }),
                );
            }
            return Promise.resolve(Response.json({ error: 'unexpected' }, { status: 404 }));
        });
        const { actions, tree } = await versioned({
            'clipper/manifest.json': manifestText('0.1.0.1', '0.2.0-beta.0'),
            'clipper/store.json': JSON.stringify({ item: ITEM, ...LISTING }),
        });

        const result = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(result?.currentVersion).toBe('0.2.0-beta.0');
    });

    it('returns null currentVersion from registry when store.json is absent or lacks an item ID', async ({ versioned }) => {
        const withoutStore = await versioned({ 'clipper/manifest.json': manifestText('1.0.0') });
        const withoutItem = await versioned({
            'clipper/manifest.json': manifestText('1.0.0'),
            'clipper/store.json': JSON.stringify(LISTING),
        });

        const missingStore = await withoutStore.actions.readCurrentVersionFromRegistry(withoutStore.tree, {});
        const missingItem = await withoutItem.actions.readCurrentVersionFromRegistry(withoutItem.tree, {});

        expect([missingStore?.currentVersion, missingItem?.currentVersion]).toStrictEqual([null, null]);
    });

    it('refuses a corrupt archive when reading registry status for a release file', async ({ workspace, onTestFinished }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({
            'clipper/manifest.json': manifestText('1.0.0'),
            'clipper/store.json': JSON.stringify({ item: ITEM, ...LISTING }),
            'out/manifest.json': '{ "manifest_version": 3, "version":',
        });
        execFileSync(...workspace.spawned('zip', ['--quiet', 'clipper.zip', 'manifest.json'], { cwd: join(workspace.root, 'out') }));
        const tree = new FsTree(workspace.root, false);
        const actions = await versionActions(ChromeVersionActions, tree, GRAPH, 'clipper');

        await expect(actions.readCurrentVersionFromRegistry(tree, { file: 'out/clipper.zip' })).rejects.toThrow(/clipper\.zip\/manifest\.json does not decode/u);
    });

    it('preserves horizontal indentation when manifest.json starts with a leading blank line', async ({ versioned }) => {
        const file = 'clipper/manifest.json';
        const { actions, tree } = await versioned({ [file]: `\n${manifestText('0.1.0')}` });

        await actions.updateProjectVersion(tree, '0.2.0-alpha.0');

        expect(tree.read(file, 'utf-8')).toBe(`\n${manifestText('0.1.0.1', '0.2.0-alpha.0')}`);
    });
});
