import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { publish } from '@rasm/nx-chrome/executors/publish/executor';
import type { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Chunk, Clock, Deferred, Effect, Fiber, Formatter, MutableRef, Scheduler, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { describe, expect, vi } from 'vitest';

const transport = vi.hoisted((): { client?: HttpClient.HttpClient | undefined; clock?: Clock.Clock | undefined; scheduler?: Scheduler.Scheduler | undefined } => ({}));

vi.mock(import('@rasm/nx/runtime'), async (actual) => {
    const { Runtime: actualRuntime } = await actual();
    const provide = <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => {
        const withClient = transport.client === undefined ? effect : Effect.provideService(effect, HttpClient.HttpClient, transport.client);
        const withClock = transport.clock === undefined ? withClient : Effect.provideService(withClient, Clock.Clock, transport.clock);
        const withScheduler = transport.scheduler === undefined ? withClock : Effect.provideService(withClock, Scheduler.Scheduler, transport.scheduler);
        return actualRuntime.provide(withScheduler);
    };
    return {
        Runtime: Object.assign(<A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => provide(effect).pipe(Effect.runPromise), {
            layer: actualRuntime.layer,
            provide,
            normalizeError: actualRuntime.normalizeError,
        }),
    };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const LISTING = { category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, data: [] };
const ROOT_API = `https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}`;
const MEDIA_API = `https://chromewebstore.googleapis.com/upload/v2/publishers/publisher-7/items/${ITEM}`;
const STATUS_CALL = `GET ${ROOT_API}:fetchStatus Bearer access-9`;
const UPLOAD_CALL = `POST ${MEDIA_API}:upload Bearer access-9`;
const PUBLISH_CALL = `POST ${ROOT_API}:publish Bearer access-9`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const revision = (state: string, crxVersion: string) => ({ state, distributionChannels: [{ crxVersion }] });

const prepareClipper = async (workspace: Workspace, stated: { readonly item?: string }, ...tags: readonly string[]) => {
    const manifest = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }';
    workspace.install(import.meta.resolve('@rasm/nx-chrome/package.json')).write({
        '.gitignore': '*.zip\nnode_modules\n',
        'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
        'clipper/manifest.json': manifest,
        'clipper/store.json': Formatter.formatJson({ ...stated, ...LISTING }),
    });
    const archive = join(workspace.root, 'clipper/clipper.zip');
    mkdirSync(dirname(archive), { recursive: true });
    const bytes = await Stream.fromIterable([Zip.file('manifest.json', new TextEncoder().encode(manifest))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
    writeFileSync(archive, bytes);
    workspace.committed(...tags);
    return workspace.graph(chrome);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('store', ({ onTestFinished }) => {
        const asked = MutableRef.make(Chunk.empty<string>());
        const requests = new Map<string, number>();
        const answers = new Map<string, readonly Response[]>();
        const waiters = new Map<number, Deferred.Deferred<void>>();
        transport.client = HttpClient.make((request, url) =>
            Effect.sync(() => {
                const said = `${request.method} ${url.href}`;
                const seen = MutableRef.updateAndGet(asked, Chunk.append([said, request.headers['authorization'] ?? ''].join(' ').trim()));
                const count = (requests.get(said) ?? 0) + 1;
                requests.set(said, count);
                const queue = answers.get(said) ?? [];
                const picked = queue.at(Math.min(count, queue.length) - 1);
                Deferred.doneUnsafe(
                    waiters.getOrInsertComputed(seen.length, () => Deferred.makeUnsafe<void>()),
                    Effect.void,
                );
                return HttpClientResponse.fromWeb(request, picked?.clone() ?? Response.json({ error: `${said} is unknown` }, { status: 404 }));
            }),
        );
        onTestFinished(() => {
            transport.client = undefined;
            transport.clock = undefined;
            transport.scheduler = undefined;
        });
        return {
            asked: () => MutableRef.get(asked).pipe(Chunk.toReadonlyArray),
            awaitRequest: (count: number) => waiters.getOrInsertComputed(count, () => Deferred.makeUnsafe<void>()),
            answer: (said: string, ...responses: readonly Response[]) => answers.set(said, responses),
        };
    })
    .extend('credentials', { auto: true }, ({}) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
    });

describe('@rasm/nx-chrome publish to Chrome Web Store', () => {
    test('skips without calling the store when store.json states no item', async ({ workspace, store, log }) => {
        const graph = await prepareClipper(workspace, {}, 'clipper@1.2.3');

        await workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' });

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped \S+clipper\.zip for https:\/\/chrome\.google\.com\/webstore\/devconsole: \S+clipper\/store\.json states no item, which deploy creates$/u));
        expect(store.asked()).toStrictEqual([]);
    });

    test.for([
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.3') }, asked: [STATUS_CALL] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '1.2.3') }, asked: [STATUS_CALL] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2') }, asked: [STATUS_CALL, UPLOAD_CALL, PUBLISH_CALL] },
        { held: { submittedItemRevisionStatus: revision('REJECTED', '1.2.3') }, asked: [STATUS_CALL, UPLOAD_CALL, PUBLISH_CALL] },
    ])('uploads then submits for review unless a live revision holds the version, here $held', async ({ held, asked }, { workspace, store }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM, ...held }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, crxVersion: '1.2.3', uploadState: 'SUCCEEDED' }));
        store.answer(`POST ${ROOT_API}:publish`, Response.json({ itemId: ITEM, state: 'PENDING_REVIEW' }));

        await workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' });

        expect(store.asked()).toStrictEqual(asked);
    });

    test('polls fetchStatus across spaced intervals while uploadState stays IN_PROGRESS, then submits for review once SUCCEEDED', async ({ workspace, store }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }), Response.json({ itemId: ITEM, lastAsyncUploadState: 'IN_PROGRESS' }), Response.json({ itemId: ITEM, lastAsyncUploadState: 'SUCCEEDED' }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, uploadState: 'IN_PROGRESS' }));
        store.answer(`POST ${ROOT_API}:publish`, Response.json({ itemId: ITEM, state: 'PENDING_REVIEW' }));
        const thirdRequest = store.awaitRequest(3);

        await Effect.gen(function* () {
            yield* Effect.withFiber((fiber) =>
                Effect.sync(() => {
                    transport.clock = fiber.getRef(Clock.Clock);
                    transport.scheduler = fiber.getRef(Scheduler.Scheduler);
                }),
            );
            const running = yield* Effect.promise(() => workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' })).pipe(Effect.forkChild);
            yield* Deferred.await(thirdRequest);
            yield* TestClock.testClockWith((clock) => Effect.promise(() => expect.poll(() => clock.stateUnsafe().sleeps.length).toBeGreaterThan(0)));
            yield* TestClock.adjust('2 seconds');
            yield* Fiber.join(running);
        }).pipe(Effect.provide(TestClock.layer()), Effect.runPromise);

        expect(store.asked()).toStrictEqual([STATUS_CALL, UPLOAD_CALL, STATUS_CALL, STATUS_CALL, PUBLISH_CALL]);
    });

    test('fails naming the upload state when the store refuses the zip, submitting nothing', async ({ workspace, store }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, crxVersion: '1.2.3', uploadState: 'FAILED' }));

        await expect(workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' })).rejects.toThrow(/clipper\.zip upload: refused \(FAILED\)/u);
        expect(store.asked()).not.toContain(PUBLISH_CALL);
    });

    test('gates nx-release-publish on HEAD tag, credentials, and dryRun', async ({ workspace, store, log }) => {
        const graph = await prepareClipper(workspace, { item: ITEM });
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }));

        await workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' });

        expect(log).toHaveBeenCalledWith('skipped clipper: no tag at HEAD');

        await workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' }, { dryRun: true });

        expect(log).toHaveBeenCalledWith('dry-run clipper: no tag at HEAD');
        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^would publish \S+clipper\.zip to https:\/\/chrome\.google\.com\/webstore\/devconsole: no version$/u));
        expect(store.asked()).toStrictEqual([STATUS_CALL]);
    });
});
