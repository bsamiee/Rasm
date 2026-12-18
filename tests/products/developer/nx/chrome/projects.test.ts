import chrome from '@rasm/nx-chrome';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }';
const LISTING = '{ "category": "Tools", "description": "Copies the tab link", "purpose": "Copy the tab link", "justifications": {}, "data": ["Web history"] }';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { manifest: 'a Manifest V2 extension', text: '{ "manifest_version": 2, "name": "Legacy", "version": "1.0.0" }' },
    { manifest: 'an Adobe UXP plugin', text: '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }' },
])('makes no project of $manifest', async ({ text }, { workspace }) => {
    const graph = await workspace.write({ 'panel/manifest.json': text }).graph(chrome);

    expect(graph.nodes).toStrictEqual({});
});

it.for([
    { folder: 'named by its folder', files: {}, project: 'clipper' },
    { folder: 'beside a workspace package', files: { 'package.json': '{ "name": "repository", "private": true, "workspaces": ["clipper"] }', 'clipper/package.json': '{ "name": "@acme/clipper", "private": true }' }, project: '@acme/clipper' },
])('makes a released project of a Manifest V3 extension $folder, delivered to the Web Store', async ({ files, project }, { workspace }) => {
    const graph = await workspace.write({ ...files, 'clipper/manifest.json': MANIFEST, 'clipper/store.json': LISTING }).graph(chrome);

    expect(Record.map(graph.nodes, ({ data }) => ({ root: data.root, tags: data.tags, targets: Record.keys(data.targets ?? {}).toSorted() }))).toStrictEqual({ [project]: { root: 'clipper', tags: ['release'], targets: ['attach', 'clean', 'deploy', 'dry-run', 'install', 'nx-release-publish', 'pack'] } });
});

it.for([
    { file: 'manifest.json cut short', files: { 'clipper/manifest.json': '{ "manifest_version": 3' }, refusal: /^clipper\/manifest\.json: undecodable/v },
    { file: 'store.json with a field the Web Store does not take', files: { 'clipper/manifest.json': MANIFEST, 'clipper/store.json': LISTING.replace('"data"', '"unlisted": true, "data"') }, refusal: /^clipper\/store\.json: undecodable/v },
])('refuses $file, naming it', async ({ files, refusal }, { workspace }) => {
    await expect(workspace.write(files).graph(chrome)).rejects.toSatisfy(matchError(refusal));
});
