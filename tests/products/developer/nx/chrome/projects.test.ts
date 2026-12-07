import fs from 'node:fs';
import chrome from '@rasm/nx-chrome';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Record } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VALID_STORE = '{"category":"Tools","description":"Copies the current tab link","purpose":"Copy the current tab link","justifications":{},"data":["Web history"]}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFabricatedTag = (tag: string) => tag.startsWith('technology:') || tag.startsWith('os:') || tag.startsWith('host:');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome discovery', () => {
    it.for([
        { case: 'a web app manifest', file: 'site/manifest.json', text: '{ "name": "Site", "short_name": "Site", "start_url": "/", "display": "standalone" }' },
        { case: 'a Manifest V2 extension', file: 'legacy/manifest.json', text: '{ "manifest_version": 2, "name": "Legacy", "version": "1.0.0" }' },
        { case: 'an Adobe UXP manifest', file: 'panel/manifest.json', text: '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }' },
    ])('infers no project from $case', async ({ file, text }, { workspace }) => {
        const graph = await workspace.write({ [file]: text }).graph(chrome);

        expect(graph.nodes).toStrictEqual({});
    });

    it('infers collapsed targets, chrome metadata, bare release tag, and zero fabricated tags for an MV3 extension', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
                'clipper/store.json': VALID_STORE,
            })
            .graph(chrome);

        const node = graph.nodes['clipper']?.data;
        const { nxReleaseConfig } = await createNxReleaseConfig(graph, await createProjectFileMapUsingProjectGraph(graph), readNxJson(workspace.root).release);

        expect({
            root: node?.root,
            technologies: node?.metadata?.technologies,
            released: (node?.tags ?? []).includes('release'),
            fabricatedTags: (node?.tags ?? []).filter(isFabricatedTag),
            targets: Record.keys(node?.targets ?? {}).toSorted(),
            releaseProjects: Record.values(nxReleaseConfig?.groups ?? {})
                .flatMap(({ projects }) => projects)
                .toSorted(),
        }).toStrictEqual({
            root: 'clipper',
            technologies: ['chrome'],
            released: true,
            fabricatedTags: [],
            targets: ['attach', 'clean', 'deploy', 'dry-run', 'install', 'nx-release-publish', 'pack'],
            releaseProjects: ['clipper'],
        });
    });

    it('keeps the name stated by a workspace package.json beside manifest.json', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["extensions/*"] }',
                'extensions/clipper/package.json': '{ "name": "@scope/clipper", "private": true }',
                'extensions/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
            })
            .graph(chrome);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['@scope/clipper']);
        expect(graph.nodes['@scope/clipper']?.data.root).toBe('extensions/clipper');
    });

    it('refuses a malformed manifest.json or a store.json with excess properties', async ({ workspace }) => {
        const brokenManifest = workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3' }).graph(chrome);

        await expect(brokenManifest).rejects.toSatisfy(refused(/^clipper\/manifest\.json does not decode/u));

        const badStore = workspace
            .write({
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
                'clipper/store.json': '{"category":"Tools","description":"Copies the current tab link","purpose":"Copy the current tab link","justifications":{},"data":["Web history"],"unknownKey":true}',
            })
            .graph(chrome);

        await expect(badStore).rejects.toSatisfy(refused(/^clipper\/store\.json does not decode/u));
    });

    it('supports custom target names, credential, and publisher options', async ({ workspace }) => {
        const graph = await workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph(chrome, {
            packTargetName: 'zip',
            deployTargetName: 'store-deploy',
            dryRunTargetName: 'store-preview',
            credential: 'CUSTOM_CWS_TOKEN',
            publisher: 'CUSTOM_CWS_PUB',
        });

        const targets = graph.nodes['clipper']?.data.targets ?? {};

        expect(Record.keys(targets).toSorted()).toStrictEqual(['attach', 'clean', 'install', 'nx-release-publish', 'store-deploy', 'store-preview', 'zip']);
        expect(targets['store-preview']?.options).toMatchObject({ dryRun: true, outputsOf: 'store-deploy' });
        expect(targets['nx-release-publish']?.executor).toBe('@rasm/nx-chrome:publish');
        expect(targets['nx-release-publish']?.options).toStrictEqual({ credential: 'CUSTOM_CWS_TOKEN', publisher: 'CUSTOM_CWS_PUB', deployTarget: 'store-deploy' });
        expect(graph.nodes['clipper']?.data.release?.version?.versionActionsOptions).toStrictEqual({ credential: 'CUSTOM_CWS_TOKEN', publisher: 'CUSTOM_CWS_PUB' });
    });

    it('omits preTasksExecution and postTasksExecution hooks for fast-path Nx loading', () => {
        expect('preTasksExecution' in chrome).toBe(false);
        expect('postTasksExecution' in chrome).toBe(false);
    });

    it('reuses cached nodes across warm passes without reading manifest.json or directory listings', async ({ workspace }) => {
        workspace.write({
            'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
            'site/manifest.json': '{ "name": "Site", "short_name": "Site" }',
        });
        const files = ['clipper/manifest.json', 'site/manifest.json'] as const;
        const context = { workspaceRoot: workspace.root, nxJsonConfiguration: {} };
        const createNodes = chrome.createNodes?.[1];
        const first = await createNodes?.(files, {}, context);

        const openSpy = vi.spyOn(fs, 'open');
        const readSpy = vi.spyOn(fs, 'readFile');
        const readdirSpy = vi.spyOn(fs, 'readdir');
        const second = await createNodes?.(files, {}, context);

        expect(first?.map(([file, result]) => [file, Record.keys(result.projects ?? {})])).toStrictEqual([
            ['clipper/manifest.json', ['clipper']],
            ['site/manifest.json', []],
        ]);
        expect([second, openSpy.mock.calls.length, readSpy.mock.calls.length, readdirSpy.mock.calls.length]).toStrictEqual([first, 0, 0, 0]);
    });
});
