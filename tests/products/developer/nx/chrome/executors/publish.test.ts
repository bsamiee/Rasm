import chrome from '@rasm/nx-chrome';
import { publish } from '@rasm/nx-chrome/executors/publish/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, type Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const LISTING = { category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, data: [] };
const MANIFEST = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }';
const STATUS = `GET /v2/publishers/publisher-7/items/${ITEM}:fetchStatus`;
const UPLOAD = `POST /upload/v2/publishers/publisher-7/items/${ITEM}:upload`;
const PUBLISH = `POST /v2/publishers/publisher-7/items/${ITEM}:publish`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const revision = (state: string, version: string) => ({ state, distributionChannels: [{ crxVersion: version }] });

const test = Workspace.it.extend('store', async ({ workspace }) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);
    vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
    vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
    workspace.install(import.meta.resolve('@rasm/nx-chrome/package.json')).write({ '.gitignore': '*.zip\nnode_modules\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', 'clipper/manifest.json': MANIFEST });
    await workspace.zip('clipper/clipper.zip', { 'manifest.json': MANIFEST });
    return {
        publishes: async (listing: object, answers: Record.ReadonlyRecord<string, readonly object[]>) => {
            const said = (input: string | URL | Request, init?: RequestInit) => `${init?.method ?? 'GET'} ${new URL(input instanceof Request ? input.url : input).pathname}${new Headers(init?.headers).get('authorization') === 'Bearer access-9' ? '' : ' unsigned'}`;
            const fetched = vi.spyOn(globalThis, 'fetch');
            fetched.mockImplementation((input, init) => {
                const call = said(input, init);
                const listed = answers[call] ?? [];
                const answer = listed[Math.min(fetched.mock.calls.filter(([each, held]) => said(each, held) === call).length, listed.length) - 1];
                return Promise.resolve(answer === undefined ? Response.json({ error: call }, { status: 404 }) : Response.json(answer));
            });
            workspace.write({ 'clipper/store.json': Formatter.formatJson({ ...listing, ...LISTING }) }).committed('clipper@1.2.3');
            const graph = await workspace.graph(chrome);
            const [ended] = await Promise.allSettled([workspace.execute(publish, { graph, project: 'clipper', target: 'nx-release-publish' })]);
            return { ended, asked: fetched.mock.calls.map(([input, init]) => said(input, init)) };
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { store: 'publishes the version', held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.3') }, asked: [STATUS] },
    { store: 'reviews the version', held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '1.2.3') }, asked: [STATUS] },
    { store: 'publishes an earlier version', held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2') }, asked: [STATUS, UPLOAD, PUBLISH] },
    { store: 'rejected the version', held: { submittedItemRevisionStatus: revision('REJECTED', '1.2.3') }, asked: [STATUS, UPLOAD, PUBLISH] },
])('submits the archive for review only when the Web Store neither publishes nor reviews its version, here when it $store', async ({ held, asked }, { store }) => {
    const published = await store.publishes({ item: ITEM }, { [STATUS]: [{ itemId: ITEM, ...held }], [UPLOAD]: [{ itemId: ITEM, crxVersion: '1.2.3', uploadState: 'SUCCEEDED' }], [PUBLISH]: [{ itemId: ITEM, state: 'PENDING_REVIEW' }] });

    expect(published).toMatchObject({ ended: { status: 'fulfilled' }, asked });
});

test('submits for review once an upload the Web Store still processes succeeds', async ({ store }) => {
    const published = await store.publishes({ item: ITEM }, { [STATUS]: [{ itemId: ITEM }, { itemId: ITEM, lastAsyncUploadState: 'IN_PROGRESS' }, { itemId: ITEM, lastAsyncUploadState: 'SUCCEEDED' }], [UPLOAD]: [{ itemId: ITEM, uploadState: 'IN_PROGRESS' }], [PUBLISH]: [{ itemId: ITEM, state: 'PENDING_REVIEW' }] });

    expect(published).toMatchObject({ ended: { status: 'fulfilled' }, asked: [STATUS, UPLOAD, STATUS, STATUS, PUBLISH] });
});

test('fails naming the upload state when the Web Store refuses the archive, submitting nothing', async ({ store }) => {
    const { ended, asked } = await store.publishes({ item: ITEM }, { [STATUS]: [{ itemId: ITEM }], [UPLOAD]: [{ itemId: ITEM, uploadState: 'FAILED' }] });

    expect('reason' in ended ? ended.reason : ended).toSatisfy(matchError(/clipper\.zip upload: refused \(FAILED\)/v));
    expect(asked).toStrictEqual([STATUS, UPLOAD]);
});

test('skips an extension whose store.json names no item, asking the Web Store nothing', async ({ store }) => {
    await expect(store.publishes({}, {})).resolves.toStrictEqual({ ended: { status: 'fulfilled', value: { success: true } }, asked: [] });
});
