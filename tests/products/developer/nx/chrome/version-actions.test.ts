import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { effect } from '@effect/vitest';
import type { ProjectGraph, Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import ChromeVersionActions from '@rasm/nx-chrome/version-actions';
import type { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record, Schema, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect, vi } from 'vitest';

const transport = vi.hoisted((): { client?: HttpClient.HttpClient | undefined } => ({}));

vi.mock(import('@rasm/nx/runtime'), async (actual) => {
    const { Runtime: actualRuntime } = await actual();
    const provide = <A, E>(program: Effect.Effect<A, E, Runtime['Services']>) => actualRuntime.provide(transport.client === undefined ? program : Effect.provideService(program, HttpClient.HttpClient, transport.client));
    return {
        Runtime: Object.assign(<A, E>(program: Effect.Effect<A, E, Runtime['Services']>) => provide(program).pipe(Effect.runPromise), {
            layer: actualRuntime.layer,
            provide,
            normalizeError: actualRuntime.normalizeError,
        }),
    };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = 'clipper/manifest.json';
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

const test = Workspace.it.extend('versioned', ({}) => async (files: Record.ReadonlyRecord<string, string>) => {
    const tree: Tree = createTreeWithEmptyWorkspace();
    Record.toEntries(files).forEach(([path, text]) => tree.write(path, text));
    const actions = await Workspace.versionActions(ChromeVersionActions, { tree, graph: GRAPH, project: 'clipper' });
    return { actions, tree };
});

describe('@rasm/nx-chrome version actions', () => {
    const propTree = createTreeWithEmptyWorkspace();
    propTree.write(FILE, manifestText('1.0.0'));
    const initialized = Workspace.versionActions(ChromeVersionActions, { tree: propTree, graph: GRAPH, project: 'clipper' });

    effect.prop(
        'rewrites stable major.minor.patch versions preserving formatting and reading back the exact version',
        { parts: Schema.Tuple([Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 })), Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 })), Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 }))]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const actions = yield* Effect.promise(() => initialized);
            propTree.write(FILE, manifestText('1.0.0'));

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, version));

            assert.deepStrictEqual([propTree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [manifestText(version), { currentVersion: version, manifestPath: FILE }]);
        }),
        { arbitrary: { seed: 42_001 } },
    );

    test('writes strictly increasing integer version and version_name across prereleases, removing version_name on final release', async ({ versioned }) => {
        const { actions, tree } = await versioned({ [FILE]: manifestText('0.1.0') });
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
            const parsed = Schema.decodeSync(StoredManifest)(tree.read(FILE, 'utf-8') ?? '{}');
            const found = await actions.readCurrentVersionFromSourceManifest(tree);
            return [...held, { read: found?.currentVersion, version: parsed.version, versionName: parsed.version_name }];
        }, Promise.resolve<readonly object[]>([]));

        expect(observed).toStrictEqual(steps.map(({ next, chromeVersion, versionName }) => ({ read: next, version: chromeVersion, versionName })));
    });

    test.for(['1.1.0+build.1', '70000.0.0'])('refuses invalid Chrome SemVer %s without modifying the manifest', async (invalid, { versioned }) => {
        const initial = manifestText('1.0.0');
        const { actions, tree } = await versioned({ [FILE]: initial });

        await expect(actions.updateProjectVersion(tree, invalid)).rejects.toThrow(`not ${invalid}`);
        expect(tree.read(FILE, 'utf-8')).toBe(initial);
    });

    test('refuses to version a manifest whose version a duplicate key shadows, writing nothing', async ({ versioned }) => {
        const input = '{ "manifest_version": 3, "name": "Clipper", "version": "1.0.0", "version": "5.5.5" }';
        const { actions, tree } = await versioned({ [FILE]: input });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${FILE} writing 1.1.0: refused (5.5.5)`);
        expect(tree.read(FILE, 'utf-8')).toBe(input);
    });

    test('reads live crxVersion from :fetchStatus and matches prerelease version_name to local integer version', async ({ versioned, onTestFinished }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        const answers = new Map([[`https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}:fetchStatus Bearer access-9`, Response.json({ publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') })]]);
        transport.client = HttpClient.make((request, url) => Effect.succeed(HttpClientResponse.fromWeb(request, answers.get(`${url.href} ${request.headers['authorization']}`)?.clone() ?? Response.json({ error: 'unexpected' }, { status: 404 }))));
        onTestFinished(() => {
            transport.client = undefined;
        });
        const { actions, tree } = await versioned({
            [FILE]: manifestText('0.1.0.1', '0.2.0-beta.0'),
            'clipper/store.json': Formatter.formatJson({ item: ITEM, ...LISTING }),
        });

        const result = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(result?.currentVersion).toBe('0.2.0-beta.0');
    });

    test('returns null currentVersion from registry when store.json is absent or lacks an item ID', async ({ versioned }) => {
        const withoutStore = await versioned({ [FILE]: manifestText('1.0.0') });
        const withoutItem = await versioned({
            [FILE]: manifestText('1.0.0'),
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
            [FILE]: manifestText('1.0.0'),
            'clipper/store.json': Formatter.formatJson({ item: ITEM, ...LISTING }),
        });
        const archive = join(workspace.root, 'out/clipper.zip');
        mkdirSync(dirname(archive), { recursive: true });
        const bytes = await Stream.fromIterable([Zip.file('manifest.json', new TextEncoder().encode('{ "manifest_version": 3, "version":'))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
        writeFileSync(archive, bytes);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(ChromeVersionActions, { tree, graph: GRAPH, project: 'clipper' });

        await expect(actions.readCurrentVersionFromRegistry(tree, { file: 'out/clipper.zip' })).rejects.toThrow(/clipper\.zip\/manifest\.json: undecodable/u);
    });

    test('preserves horizontal indentation when manifest.json starts with a leading blank line', async ({ versioned }) => {
        const { actions, tree } = await versioned({ [FILE]: `\n${manifestText('0.1.0')}` });

        await actions.updateProjectVersion(tree, '0.2.0-alpha.0');

        expect(tree.read(FILE, 'utf-8')).toBe(`\n${manifestText('0.1.0.1', '0.2.0-alpha.0')}`);
    });
});
