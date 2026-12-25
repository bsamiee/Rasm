import { posix } from 'node:path';
import { FsTree } from '@nx/devkit/internal';
import chrome from '@rasm/nx-chrome';
import ChromeVersionActions from '@rasm/nx-chrome/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const LISTING = { category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, dataUsage: [] };

const manifest = (version: string, name?: string) => `${Formatter.formatJson({ manifest_version: 3, name: 'Clipper', version, key: 'dGVzdA==', ...(name !== undefined && { version_name: name }) }, { space: 4 })}\n`;
const revision = (state: string, version: string) => ({ state, distributionChannels: [{ crxVersion: version }] });

const test = Workspace.it.extend('versioned', ({ workspace }) => async (manifestText: string, store?: { readonly itemId?: string }) => {
    const project = 'clipper';
    const file = posix.join(project, 'manifest.json');
    vi.stubEnv('CHROME_WEB_STORE_TOKEN', 'access-9');
    vi.stubEnv('CHROME_WEB_STORE_PUBLISHER', 'publisher-7');
    const graph = await workspace.write({ [file]: manifestText, ...(store !== undefined && { [posix.join(project, 'store.json')]: Formatter.formatJson({ ...LISTING, ...store }) }) }).graph(chrome);
    const tree = new FsTree(workspace.root, false);
    return { tree, file, actions: await Workspace.versionActions(ChromeVersionActions, { tree, graph, project }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { release: 'a first prerelease takes the next build number of the stable version', manifestText: manifest('0.1.0'), next: '0.2.0-alpha.0', expectedManifest: manifest('0.1.0.1', '0.2.0-alpha.0') },
    { release: 'a later prerelease takes the build number after it', manifestText: manifest('0.1.0.1', '0.2.0-alpha.0'), next: '0.2.0-rc.0', expectedManifest: manifest('0.1.0.2', '0.2.0-rc.0') },
    { release: 'the stable release after prereleases drops the build number and name', manifestText: manifest('0.1.0.2', '0.2.0-rc.0'), next: '0.2.0', expectedManifest: manifest('0.2.0') },
    { release: 'a stable release no greater than the prerelease builds before it takes the next build number', manifestText: manifest('0.2.0.3', '0.2.0-rc.2'), next: '0.2.0', expectedManifest: manifest('0.2.0.4', '0.2.0') },
])('writes a version Chrome orders above the last: $release', async ({ manifestText, next, expectedManifest }, { versioned }) => {
    const { tree, file, actions } = await versioned(manifestText);

    await actions.updateProjectVersion(tree, next);

    expect(tree.read(file, 'utf-8')).toBe(expectedManifest);
    await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toHaveProperty('currentVersion', next);
});

test.for([
    { version: '1.1.0+build.1', input: 'build metadata' },
    { version: '70000.0.0', input: 'a part above 65535' },
])('refuses $version, with $input, leaving the manifest alone', async ({ version }, { versioned }) => {
    const { tree, actions } = await versioned(manifest('1.0.0'));

    await expect(actions.updateProjectVersion(tree, version)).rejects.toThrow(`not ${version}`);
    expect(tree.listChanges()).toStrictEqual([]);
});

test.for([
    { store: 'holding the local build under review', manifestText: manifest('0.1.0.1', '0.2.0-beta.0'), status: { publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') }, current: '0.2.0-beta.0' },
    { store: 'lacking the local build', manifestText: manifest('0.1.0.2', '0.2.0-beta.1'), status: { publishedItemRevisionStatus: revision('PUBLISHED', '0.1.0'), submittedItemRevisionStatus: revision('PENDING_REVIEW', '0.1.0.1') }, current: '0.1.0.1' },
    { store: 'holding only a rejected build', manifestText: manifest('0.1.0'), status: { submittedItemRevisionStatus: revision('REJECTED', '0.1.0') }, current: null },
])('reads the registry version from a Web Store $store', async ({ manifestText, status, current }, { versioned }) => {
    vi.spyOn(globalThis, 'fetch').mockImplementation((input, init) => {
        const { method, url, headers } = new Request(input, init);
        const request = [method, url, headers.get('authorization')].join(' ');
        return Promise.resolve(request === `GET https://chromewebstore.googleapis.com/v2/publishers/publisher-7/items/${ITEM}:fetchStatus Bearer access-9` ? Response.json(status) : Response.json({ error: request }, { status: 404 }));
    });
    const { tree, actions } = await versioned(manifestText, { itemId: ITEM });

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', current);
});

test.for([{ listing: 'no store.json' }, { listing: 'a store.json naming no item ID', store: {} }])('reads no registry version for $listing, asking the Web Store nothing', async ({ store }, { versioned }) => {
    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ error: 'unexpected request' }, { status: 404 }));
    const { tree, actions } = await versioned(manifest('1.0.0'), store);

    await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toHaveProperty('currentVersion', null);
    expect(fetchSpy).not.toHaveBeenCalled();
});
