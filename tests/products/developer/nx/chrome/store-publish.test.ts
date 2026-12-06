import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { execute as publish } from '@rasm/nx-chrome/executors/publish';
import { it as workspaced, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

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

const clipperFiles = (stated: { readonly item?: string }) => ({
    '.gitignore': '*.zip\nnode_modules\n',
    'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
    'clipper/store.json': JSON.stringify({ ...stated, ...LISTING }),
});

const popResponse = (queue: Response[] | undefined): Response | undefined => {
    if (queue === undefined || queue.length === 0) {
        return;
    }
    return queue.length > 1 ? queue.shift() : queue[0];
};

const createStore = () => {
    const [asked, answers, waiters] = [new Array<string>(), new Map<string, Response[]>(), new Map<number, () => void>()];
    const handle = async (input: string | URL | Request, init?: RequestInit) => {
        const request = new Request(input, init);
        const [said, body] = [`${request.method} ${request.url}`, await request.text()];
        asked.push([said, request.headers.get('authorization') ?? '', said.includes('upload') ? '' : body].join(' ').trim());
        const picked = popResponse(answers.get(said));
        waiters.get(asked.length)?.();
        return picked?.clone() ?? Response.json({ error: `${said} is unknown` }, { status: 404 });
    };
    vi.stubGlobal('fetch', handle);
    return {
        asked: () => [...asked],
        awaitRequest: (count: number) => {
            if (asked.length >= count) {
                return Promise.resolve();
            }
            const { promise, resolve } = Promise.withResolvers<void>();
            waiters.set(count, resolve);
            return promise;
        },
        answer: (said: string, ...responses: readonly Response[]) => answers.set(said, [...responses]),
    };
};

const prepareClipper = (workspace: Workspace, stated: { readonly item?: string }, ...tags: readonly string[]) => {
    workspace.install(import.meta.resolve('@rasm/nx-chrome/package.json')).write(clipperFiles(stated));
    execFileSync(...workspace.spawned('zip', ['--quiet', 'clipper.zip', 'manifest.json'], { cwd: join(workspace.root, 'clipper') }));
    workspace.committed(...tags);
    return workspace.graph(chrome);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('store', ({}, { onCleanup }) => {
        onCleanup(() => {
            vi.unstubAllGlobals();
        });
        return createStore();
    })
    .extend('credentials', { scope: 'file', auto: true }, ({}, { onCleanup }) => {
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        onCleanup(() => {
            vi.unstubAllEnvs();
        });
    });

describe('@rasm/nx-chrome publish to Chrome Web Store', () => {
    it('skips without calling the store when store.json states no item', async ({ workspace, store, log }) => {
        const graph = await prepareClipper(workspace, {}, 'clipper@1.2.3');

        await workspace.execute(publish, graph, 'clipper', 'nx-release-publish');

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped \S+clipper\.zip for https:\/\/chrome\.google\.com\/webstore\/devconsole: \S+clipper\/store\.json states no item, which deploy creates$/u));
        expect(store.asked()).toStrictEqual([]);
    });

    it.for([
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.3') }, asked: [STATUS_CALL] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '1.2.3') }, asked: [STATUS_CALL] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2') }, asked: [STATUS_CALL, UPLOAD_CALL, PUBLISH_CALL] },
        { held: { submittedItemRevisionStatus: revision('REJECTED', '1.2.3') }, asked: [STATUS_CALL, UPLOAD_CALL, PUBLISH_CALL] },
        { held: {}, asked: [STATUS_CALL, UPLOAD_CALL, PUBLISH_CALL] },
    ])('uploads then submits for review unless a live revision holds the version, here $held', async ({ held, asked }, { workspace, store }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM, ...held }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, crxVersion: '1.2.3', uploadState: 'SUCCEEDED' }));
        store.answer(`POST ${ROOT_API}:publish`, Response.json({ itemId: ITEM, state: 'PENDING_REVIEW' }));

        await workspace.execute(publish, graph, 'clipper', 'nx-release-publish');

        expect(store.asked()).toStrictEqual(asked);
    });

    it('polls fetchStatus across spaced intervals while uploadState stays IN_PROGRESS, then submits for review once SUCCEEDED', async ({ workspace, store, onTestFinished }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }), Response.json({ itemId: ITEM, lastAsyncUploadState: 'IN_PROGRESS' }), Response.json({ itemId: ITEM, lastAsyncUploadState: 'SUCCEEDED' }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, uploadState: 'IN_PROGRESS' }));
        store.answer(`POST ${ROOT_API}:publish`, Response.json({ itemId: ITEM, state: 'PENDING_REVIEW' }));
        vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
        onTestFinished(() => {
            vi.useRealTimers();
        });

        const pending = workspace.execute(publish, graph, 'clipper', 'nx-release-publish');
        await store.awaitRequest(3);
        await vi.advanceTimersByTimeAsync(2000);
        await pending;

        expect(store.asked()).toStrictEqual([STATUS_CALL, UPLOAD_CALL, STATUS_CALL, STATUS_CALL, PUBLISH_CALL]);
    });

    it('fails naming the upload state when the store refuses the zip, submitting nothing', async ({ workspace, store }) => {
        const graph = await prepareClipper(workspace, { item: ITEM }, 'clipper@1.2.3');
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }));
        store.answer(`POST ${MEDIA_API}:upload`, Response.json({ itemId: ITEM, crxVersion: '1.2.3', uploadState: 'FAILED' }));

        await expect(workspace.execute(publish, graph, 'clipper', 'nx-release-publish')).rejects.toThrow(/uploads to https:\/\/chrome\.google\.com\/webstore\/devconsole in state FAILED/u);
        expect(store.asked()).not.toContain(PUBLISH_CALL);
    });

    it('gates nx-release-publish on HEAD tag, credentials, and dryRun', async ({ workspace, store, log }) => {
        const graph = await prepareClipper(workspace, { item: ITEM });
        store.answer(`GET ${ROOT_API}:fetchStatus`, Response.json({ itemId: ITEM }));

        await workspace.execute(publish, graph, 'clipper', 'nx-release-publish');

        expect(log).toHaveBeenCalledWith('skipped clipper: no tag at HEAD');

        await workspace.execute(publish, graph, 'clipper', 'nx-release-publish', undefined, { dryRun: true });

        expect(log).toHaveBeenCalledWith('dry-run clipper: no tag at HEAD');
        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^would publish \S+clipper\.zip to https:\/\/chrome\.google\.com\/webstore\/devconsole: no version$/u));
        expect(store.asked()).toStrictEqual([STATUS_CALL]);
    });
});
