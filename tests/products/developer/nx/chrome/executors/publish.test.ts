import { deepStrictEqual } from 'node:assert';
import { Buffer } from 'node:buffer';
import { readFileSync } from 'node:fs';
import { join, sep } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { publishExecutor } from '@rasm/nx-chrome/executors/publish/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const account = { publisher: 'publisher-7', credential: 'access-9', item: 'jpignaibiiemhngfjkcpokkamffknabf' };
const extension = { manifest_version: 3, name: 'Clipper', version: '1.2.3' };
const itemPath = `v2/publishers/${account.publisher}/items/${account.item}`;
const request = { status: `GET /${itemPath}:fetchStatus`, upload: `POST /upload/${itemPath}:upload`, review: `POST /${itemPath}:publish` };

const ARCHIVE = 'clipper/clipper.zip';
const DASHBOARD = 'https://chrome.google.com/webstore/devconsole';

const revision = (state: string, version: string) => ({ state, distributionChannels: [{ crxVersion: version }] });

const test = Workspace.it.extend('publishArchive', async ({ workspace }) => {
    const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
    vi.stubEnv('CHROME_WEB_STORE_TOKEN', account.credential);
    vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', account.publisher);
    const manifest = Formatter.formatJson(extension);
    workspace.install(import.meta.resolve('@rasm/nx-chrome/package.json')).write({ '.gitignore': '*.zip\nnode_modules\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', 'clipper/manifest.json': manifest });
    await workspace.zip(ARCHIVE, { 'manifest.json': manifest, 'service-worker.js': 'console.info("loaded");\n' });
    const zip = readFileSync(join(workspace.root, ARCHIVE));
    return async (answers: Record.ReadonlyRecord<string, readonly object[]>, { item = account.item, options = {} }: { readonly item?: string | null; readonly options?: object } = {}) => {
        const exchanges = Record.map(answers, (values) => ({ remaining: values.values(), last: values.at(-1) }));
        const requests = vi.fn<(call: string) => void>();
        const submitted = vi.fn<(body: unknown) => void>();
        vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
            const received = new Request(input, init);
            const { origin, pathname, search } = new URL(received.url);
            const call = `${received.method} ${pathname}`;
            requests(call);
            const body = call === request.upload ? Buffer.from(await received.arrayBuffer()) : null;
            await (call === request.review ? received.json().then(submitted) : undefined);
            const exchange = exchanges[call];
            const answer = exchange?.remaining.next().value ?? exchange?.last;
            deepStrictEqual(
                [origin, search, received.headers.get('authorization'), received.headers.get('content-type'), body],
                ['https://chromewebstore.googleapis.com', '', `Bearer ${account.credential}`, ...({ [request.upload]: ['application/zip', zip], [request.review]: ['application/json', null] }[call] ?? [null, null])],
            );
            return answer === undefined ? Response.json({ error: call }, { status: 404 }) : Response.json({ itemId: item, ...answer });
        });
        workspace.write({ 'clipper/store.json': Formatter.formatJson({ ...(item !== null && { itemId: item }), category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, dataUsage: [] }) }).committed(`clipper@${extension.version}`);
        const graph = await workspace.graph(chrome);
        const [ended] = await Promise.allSettled([workspace.execute(publishExecutor, { graph, project: 'clipper', target: 'nx-release-publish' }, options)]);
        return { ended, requests: requests.mock.calls.flat(), submitted: submitted.mock.calls.flat(), printed: log.mock.calls.flat().map((line) => `${line}`.replaceAll(join(workspace.root, sep), '')) };
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { store: 'publishes the version', itemStatus: { publishedItemRevisionStatus: revision('PUBLISHED', extension.version) }, requests: [request.status], printed: `skipped ${ARCHIVE} for ${DASHBOARD}: 1.2.3 PUBLISHED` },
    { store: 'reviews the version', itemStatus: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2'), submittedItemRevisionStatus: revision('PENDING_REVIEW', extension.version) }, requests: [request.status], printed: `skipped ${ARCHIVE} for ${DASHBOARD}: 1.2.2 PUBLISHED, 1.2.3 PENDING_REVIEW` },
    { store: 'publishes an earlier version', itemStatus: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2') }, requests: [request.status, request.upload, request.review], printed: `${ARCHIVE} to ${DASHBOARD}: PENDING_REVIEW, Broad host permissions delay the review` },
    { store: 'rejected the version', itemStatus: { submittedItemRevisionStatus: revision('REJECTED', extension.version) }, requests: [request.status, request.upload, request.review], printed: `${ARCHIVE} to ${DASHBOARD}: PENDING_REVIEW, Broad host permissions delay the review` },
])('submits the archive for review only when the Web Store neither publishes nor reviews its version, here when it $store', async ({ itemStatus, requests, printed }, { publishArchive }) => {
    const published = await publishArchive({ [request.status]: [itemStatus], [request.upload]: [{ crxVersion: extension.version, uploadState: 'SUCCEEDED' }], [request.review]: [{ state: 'PENDING_REVIEW', warningInfo: { warnings: [{ description: 'Broad host permissions delay the review' }] } }] });

    expect(published).toMatchObject({ ended: { status: 'fulfilled' }, requests, printed: [printed] });
});

test.for([
    { options: {}, body: { publishType: 'DEFAULT_PUBLISH', blockOnWarnings: false } },
    { options: { staged: true, deployPercentage: 5, blockOnWarnings: true }, body: { publishType: 'STAGED_PUBLISH', blockOnWarnings: true, deployInfos: [{ deployPercentage: 5 }] } },
])('submits the release $options state', async ({ options, body }, { publishArchive }) => {
    const { submitted } = await publishArchive({ [request.status]: [{}], [request.upload]: [{ uploadState: 'SUCCEEDED' }], [request.review]: [{ state: 'PENDING_REVIEW' }] }, { options });

    expect(submitted).toStrictEqual([body]);
});

test('names the variable a release lacks, asking the Web Store nothing', async ({ publishArchive }) => {
    vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', undefined);

    const { ended, requests } = await publishArchive({});

    expect('reason' in ended ? ended.reason : ended).toSatisfy(matchError(/CHROME_WEB_STORE_PUBLISHER/v));
    expect(requests).toStrictEqual([]);
});

test('skips an extension whose store.json names no item ID, asking the Web Store nothing', async ({ publishArchive }) => {
    await expect(publishArchive({}, { item: null })).resolves.toStrictEqual({ ended: { status: 'fulfilled', value: { success: true } }, requests: [], submitted: [], printed: [`skipped ${ARCHIVE} for ${DASHBOARD}: clipper/store.json states no itemId, which its first deploy creates`] });
});
