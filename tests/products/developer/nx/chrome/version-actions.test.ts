import { FsTree } from '@nx/devkit/internal';
import chrome from '@rasm/nx-chrome';
import ChromeVersionActions from '@rasm/nx-chrome/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, type Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'clipper/manifest.json';
const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const LISTING = Formatter.formatJson({ item: ITEM, category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, data: [] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, name?: string) => `${Formatter.formatJson({ manifest_version: 3, name: 'Clipper', version, ...(name !== undefined && { version_name: name }), key: 'dGVzdA==' }, { space: 4 })}\n`;
const revision = (state: string, version: string) => ({ state, distributionChannels: [{ crxVersion: version }] });

const test = Workspace.it.extend('versioned', ({ workspace }) => async (files: Record.ReadonlyRecord<string, string>) => {
    vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
    vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
    const graph = await workspace.write(files).graph(chrome);
    const tree = new FsTree(workspace.root, false);
    return { tree, actions: await Workspace.versionActions(ChromeVersionActions, { tree, graph, project: 'clipper' }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { release: 'a first prerelease takes the next build number of the stable version', held: manifest('0.1.0'), next: '0.2.0-alpha.0', written: manifest('0.1.0.1', '0.2.0-alpha.0') },
    { release: 'a later prerelease takes the build number after it', held: manifest('0.1.0.1', '0.2.0-alpha.0'), next: '0.2.0-rc.0', written: manifest('0.1.0.2', '0.2.0-rc.0') },
    { release: 'the stable release after prereleases drops the build number and name', held: manifest('0.1.0.2', '0.2.0-rc.0'), next: '0.2.0', written: manifest('0.2.0') },
    { release: 'a stable release no greater than the prerelease builds before it takes the next build number', held: manifest('0.2.0.3', '0.2.0-rc.2'), next: '0.2.0', written: manifest('0.2.0.4', '0.2.0') },
])('writes a version Chrome orders above the last: $release', async ({ held, next, written }, { versioned }) => {
    const { tree, actions } = await versioned({ [MANIFEST]: held });

    await actions.updateProjectVersion(tree, next);

    expect(tree.read(MANIFEST, 'utf-8')).toBe(written);
    await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toHaveProperty('currentVersion', next);
});

test.for([
    { version: '1.1.0+build.1', input: 'build metadata' },
    { version: '70000.0.0', input: 'a part above 65535' },
])('refuses $version, with $input, leaving the manifest alone', async ({ version }, { versioned }) => {
    const { tree, actions } = await versioned({ [MANIFEST]: manifest('1.0.0') });

    await expect(actions.updateProjectVersion(tree, version)).rejects.toThrow(`not ${version}`);
    expect(tree.listChanges()).toStrictEqual([]);
});

test.for([
    { store: 'holding the local build under review', held: manifest('0.1.0.1', '0.2.0-beta.0'), status: { publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') }, current: '0.2.0-beta.0' },
    { store: 'lacking the local build', held: manifest('0.1.0.2', '0.2.0-beta.1'), status: { publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') }, current: '0.1.0.1' },
    { store: 'holding only a rejected build', held: manifest('0.1.0'), status: { submittedItemRevisionStatus: revision('REJECTED', '0.1.0') }, current: null },
])('reads the registry version from a Web Store $store', async ({ held, status, current }, { versioned }) => {
    vi.spyOn(globalThis, 'fetch').mockImplementation((input, init) => {
        const { method, url, headers } = new Request(input, init);
        const asked = [method, url, headers.get('authorization')].join(' ');
        return Promise.resolve(asked === `GET https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}:fetchStatus Bearer access-9` ? Response.json(status) : Response.json({ error: asked }, { status: 404 }));
    });
    const { tree, actions } = await versioned({ [MANIFEST]: held, 'clipper/store.json': LISTING });

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', current);
});

test.for([
    { listing: 'no store.json', files: {} },
    { listing: 'a store.json naming no item', files: { 'clipper/store.json': LISTING.replace(`"item": "${ITEM}",`, '') } },
])('reads no registry version for $listing, asking the Web Store nothing', async ({ files }, { versioned }) => {
    const asked = vi.spyOn(globalThis, 'fetch');
    const { tree, actions } = await versioned({ [MANIFEST]: manifest('1.0.0'), ...files });

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', null);
    expect(asked).not.toHaveBeenCalled();
});

test('refuses a released archive whose manifest is cut short', async ({ workspace, versioned }) => {
    await workspace.zip('out/clipper.zip', { 'manifest.json': '{ "manifest_version": 3, "version":' });
    const { tree, actions } = await versioned({ [MANIFEST]: manifest('1.0.0'), 'clipper/store.json': LISTING });

    await expect(actions.readCurrentVersionFromRegistry(tree, { file: 'out/clipper.zip' })).rejects.toThrow(/clipper\.zip\/manifest\.json: undecodable/v);
});
