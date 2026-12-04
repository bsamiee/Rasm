import { execFileSync } from 'node:child_process';
import { createNodes } from '@rasm/nx-distribution';
import { execute } from '@rasm/nx-distribution/executors/release-publish';
import { it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const extension = { 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' };
const item = 'jpignaibiiemhngfjkcpokkamffknabf';
const listing = { category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, data: [] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const revision = (state: string, crxVersion: string) => ({ state, distributionChannels: [{ crxVersion }] });
const clipper = (stated: { readonly item?: string }) => ({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }', 'clipper/store.json': JSON.stringify({ ...stated, ...listing }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('store', ({}) => {
        const [asked, answers] = [new Array<string>(), new Map<string, Response>()];
        vi.stubGlobal('fetch', async (input: string | URL | Request, init?: RequestInit) => {
            const request = new Request(input, init);
            const [said, body] = [`${request.method} ${request.url}`, await request.text()];
            asked.push([said, request.headers.get('authorization') ?? '', said.includes('upload') ? '' : body].join(' ').trim());
            return answers.get(said)?.clone() ?? Response.json({ error: `${said} is unknown` }, { status: 404 });
        });
        return { asked: () => [...asked], answer: (said: string, response: Response) => answers.set(said, response) };
    })
    .extend('credentials', { scope: 'file', auto: true }, ({}, { onCleanup }) => {
        vi.stubEnv('BLENDER_EXTENSIONS_TOKEN', 'token-4');
        vi.stubEnv('BLANK_TOKEN', '');
        vi.stubEnv('UNSET_TOKEN', undefined);
        vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
        vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
        onCleanup(() => {
            vi.unstubAllEnvs();
        });
    })
    .extend('published', ({ workspace }) => async (files: Readonly<Record<string, string>>, archive: readonly [folder: string, name: string, member: string], tags: readonly string[]) => {
        workspace.write({ '.gitignore': '*.zip\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', ...files });
        execFileSync(...workspace.spawned('zip', ['--quiet', archive[1], archive[2]], { cwd: `${workspace.root}/${archive[0]}` }));
        workspace.committed(...tags);
        const graph = await workspace.graph({ createNodes });
        const [name = ''] = Object.keys(graph.nodes);
        return (options: Readonly<Record<string, unknown>> = {}) => execute({ ...graph.nodes[name]?.data.targets?.['nx-release-publish']?.options, ...options }, workspace.context(graph, name, 'nx-release-publish'));
    });

describe('nx-release-publish to the Blender extensions platform', () => {
    it('skips where HEAD holds no tag of the project', async ({ published, store, log }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], []);

        await publish();

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped marker_tools: /u));
        expect(store.asked()).toStrictEqual([]);
    });

    it.for(['UNSET_TOKEN', 'BLANK_TOKEN'])('skips naming the credential variable where it is %s', async (credential, { published, store, log }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], ['marker_tools@1.2.3']);

        await publish({ credential });

        expect(log).toHaveBeenCalledWith(expect.stringMatching(new RegExp(`^skipped \\S+marker_tools-1\\.2\\.3\\.zip for https://extensions\\.blender\\.org: ${credential} not set$`, 'u')));
        expect(store.asked()).toStrictEqual([]);
    });

    it.for([
        { listed: '1.2.2', printed: /^would publish \S+marker_tools-1\.2\.3\.zip to https:\/\/extensions\.blender\.org: lists 1\.2\.2$/u },
        { listed: '1.2.3', printed: /^skipped \S+marker_tools-1\.2\.3\.zip for https:\/\/extensions\.blender\.org: lists 1\.2\.3$/u },
    ])('prints what the store lists and uploads nothing under a dry run, tagged or not, here $listed', async ({ listed, printed }, { published, store, log }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], []);
        store.answer('GET https://extensions.blender.org/api/v1/extensions/', Response.json({ data: [{ id: 'marker_tools', version: listed }] }));

        await publish({ dryRun: true });

        expect(log).toHaveBeenCalledWith(expect.stringMatching(printed));
        expect(store.asked()).toStrictEqual(['GET https://extensions.blender.org/api/v1/extensions/']);
    });

    it.for([
        { listed: '1.2.3', asked: ['GET https://extensions.blender.org/api/v1/extensions/'] },
        { listed: '1.2.2', asked: ['GET https://extensions.blender.org/api/v1/extensions/', 'POST https://extensions.blender.org/api/v1/extensions/marker_tools/versions/upload/ Bearer token-4'] },
    ])('uploads under the token only where the store lists $listed in place of 1.2.3', async ({ listed, asked }, { published, store }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], ['marker_tools@1.2.3']);
        store.answer('GET https://extensions.blender.org/api/v1/extensions/', Response.json({ data: [{ id: 'marker_tools', version: listed }] }));
        store.answer('POST https://extensions.blender.org/api/v1/extensions/marker_tools/versions/upload/', Response.json({}));

        await publish();

        expect(store.asked()).toStrictEqual(asked);
    });

    it('names the first upload by hand where the store holds no such extension', async ({ published, store, log }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], ['marker_tools@1.2.3']);
        store.answer('GET https://extensions.blender.org/api/v1/extensions/', Response.json({ data: [] }));

        await expect(publish()).resolves.toStrictEqual({ success: true });

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/holds no extension marker_tools, its first version uploads by hand at https:\/\/extensions\.blender\.org\/submit\//u));
    });

    it('refuses where the build it depends on wrote no archive, naming the task', async ({ workspace, published }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], ['marker_tools@1.2.3']);
        workspace.remove('tools/marker_tools-1.2.3.zip');

        await expect(publish()).rejects.toThrow(/^marker_tools:nx-release-publish depends on \S+, which wrote no file its dependentTasksOutputFiles inputs match$/u);
    });

    it('refuses an archive whose manifest does not decode, naming it', async ({ workspace, published }) => {
        const publish = await published(extension, ['tools', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], ['marker_tools@1.2.3']);
        workspace.write({ 'tools/blender_manifest.toml': 'id = "torn\n' });
        execFileSync(...workspace.spawned('zip', ['--quiet', 'marker_tools-1.2.3.zip', 'blender_manifest.toml'], { cwd: `${workspace.root}/tools` }));

        await expect(publish()).rejects.toThrow(/marker_tools-1\.2\.3\.zip\S* does not decode/u);
    });
});

describe('nx-release-publish to the Chrome Web Store', () => {
    const [root, media] = ['v2', 'upload/v2'].map((path) => `https://chromewebstore.googleapis.com/${path}/publishers/publisher-7/items/${item}`);
    const [status, upload, submit] = [`GET ${root}:fetchStatus`, `POST ${media}:upload`, `POST ${root}:publish`].map((said) => `${said} Bearer access-9`);
    const archive = ['clipper', 'Clipper.zip', 'manifest.json'] as const;

    it('names deploy--chrome and calls no store where store.json states no item', async ({ published, store, log }) => {
        const publish = await published(clipper({}), archive, ['clipper@1.2.3']);

        await publish();

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped \S+Clipper\.zip for https:\/\/chrome\.google\.com\/webstore\/devconsole: \S+clipper\/store\.json states no item, which deploy--chrome creates$/u));
        expect(store.asked()).toStrictEqual([]);
    });

    it.for([
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.3') }, asked: [status] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '1.2.3') }, asked: [status] },
        { held: { publishedItemRevisionStatus: revision('PUBLISHED', '1.2.2') }, asked: [status, upload, submit] },
        { held: { submittedItemRevisionStatus: revision('REJECTED', '1.2.3') }, asked: [status, upload, submit] },
        { held: {}, asked: [status, upload, submit] },
    ])('uploads then submits for review under the access token alone unless a live revision holds the version, here $held', async ({ held, asked }, { published, store }) => {
        const publish = await published(clipper({ item }), archive, ['clipper@1.2.3']);
        store.answer(`GET ${root}:fetchStatus`, Response.json({ itemId: item, ...held }));
        store.answer(`POST ${media}:upload`, Response.json({ itemId: item, crxVersion: '1.2.3', uploadState: 'SUCCEEDED' }));
        store.answer(`POST ${root}:publish`, Response.json({ itemId: item, state: 'PENDING_REVIEW' }));

        await publish();

        expect(store.asked()).toStrictEqual(asked);
    });

    it('polls the item status while the upload is in progress, then submits it for review', async ({ published, store }) => {
        const publish = await published(clipper({ item }), archive, ['clipper@1.2.3']);
        store.answer(`GET ${root}:fetchStatus`, Response.json({ itemId: item, lastAsyncUploadState: 'SUCCEEDED' }));
        store.answer(`POST ${media}:upload`, Response.json({ itemId: item, uploadState: 'IN_PROGRESS' }));
        store.answer(`POST ${root}:publish`, Response.json({ itemId: item, state: 'PENDING_REVIEW' }));

        await publish();

        expect(store.asked()).toStrictEqual([status, upload, status, submit]);
    });

    it('fails naming the upload state where the store refuses the zip, submitting nothing', async ({ published, store }) => {
        const publish = await published(clipper({ item }), archive, ['clipper@1.2.3']);
        store.answer(`GET ${root}:fetchStatus`, Response.json({ itemId: item }));
        store.answer(`POST ${media}:upload`, Response.json({ itemId: item, crxVersion: '1.2.3', uploadState: 'FAILED' }));

        await expect(publish()).rejects.toThrow(/uploads to https:\/\/chrome\.google\.com\/webstore\/devconsole in state FAILED/u);
        expect(store.asked()).not.toContain(submit);
    });
});
