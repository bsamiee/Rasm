import fs from 'node:fs';
import uxp from '@rasm/nx-uxp';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Record } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SINGLE_HOST = '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }';
const MULTI_HOST = '{ "manifestVersion": 6, "id": "com.example.suite", "name": "Suite", "version": "2.0.0", "main": "index.html", "host": [{ "app": "PS", "minVersion": "25.0.0" }, { "app": "ID", "minVersion": "20.0.0" }] }';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFabricatedTag = (tag: string) => tag.startsWith('technology:') || tag.startsWith('os:') || tag.startsWith('host:');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp discovery and hashing', () => {
    it.for([
        { case: 'a web app manifest', file: 'site/manifest.json', text: '{ "name": "Site", "short_name": "Site", "start_url": "/", "display": "standalone" }' },
        { case: 'a Chrome Manifest V3 extension', file: 'clipper/manifest.json', text: '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' },
        { case: 'a Chrome Manifest V2 extension', file: 'legacy/manifest.json', text: '{ "manifest_version": 2, "name": "Legacy", "version": "1.0.0" }' },
    ])('infers no project from $case', async ({ file, text }, { workspace }) => {
        const graph = await workspace.write({ [file]: text }).graph(uxp);

        expect(graph.nodes).toStrictEqual({});
    });

    it('infers collapsed targets, uxp + adobe metadata, bare release tag, and zero fabricated tags for single-host and multi-host UXP manifests', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'panel/manifest.json': SINGLE_HOST,
                'suite/manifest.json': MULTI_HOST,
            })
            .graph(uxp);
        const { nxReleaseConfig } = await createNxReleaseConfig(graph, await createProjectFileMapUsingProjectGraph(graph), readNxJson(workspace.root).release);

        expect(
            Record.map(graph.nodes, ({ data: { root, metadata, tags = [], targets = {} } }) => ({
                root,
                metadata,
                released: tags.includes('release'),
                fabricatedTags: tags.filter(isFabricatedTag),
                targets: Record.keys(targets).toSorted(),
            })),
        ).toStrictEqual({
            'com.example.panel': {
                root: 'panel',
                metadata: { technologies: ['uxp'], host: 'adobe' },
                released: true,
                fabricatedTags: [],
                targets: ['attach', 'clean', 'install', 'pack', 'serve'],
            },
            'com.example.suite': {
                root: 'suite',
                metadata: { technologies: ['uxp'], host: 'adobe' },
                released: true,
                fabricatedTags: [],
                targets: ['attach', 'clean', 'install', 'pack', 'serve'],
            },
        });
        expect(
            Record.values(nxReleaseConfig?.groups ?? {})
                .flatMap(({ projects }) => projects)
                .toSorted(),
        ).toStrictEqual(['com.example.panel', 'com.example.suite']);
    });

    it('keeps the name stated by a workspace package.json beside manifest.json', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["plugins/*"] }',
                'plugins/panel/package.json': '{ "name": "@scope/panel", "private": true }',
                'plugins/panel/manifest.json': SINGLE_HOST,
            })
            .graph(uxp);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['@scope/panel']);
        expect(graph.nodes['@scope/panel']?.data.root).toBe('plugins/panel');
    });

    it('refuses a malformed UXP manifest naming the file', async ({ workspace }) => {
        const broken = workspace.write({ 'panel/manifest.json': '{ "manifestVersion": 5, "host": {} }' }).graph(uxp);

        await expect(broken).rejects.toSatisfy(refused(/^panel\/manifest\.json does not decode/u));
    });

    it('supports custom target name overrides and omits pre/post execution hooks', async ({ workspace }) => {
        const graph = await workspace.write({ 'panel/manifest.json': SINGLE_HOST }).graph(uxp, {
            packTargetName: 'ccx',
            installTargetName: 'link',
            serveTargetName: 'dev',
        });
        const targets = graph.nodes['com.example.panel']?.data.targets ?? {};

        expect(Record.keys(targets).toSorted()).toStrictEqual(['attach', 'ccx', 'clean', 'dev', 'link']);
        expect(['preTasksExecution' in uxp, 'postTasksExecution' in uxp]).toStrictEqual([false, false]);
    });

    it('reuses cached nodes across warm passes without reading manifest.json or directory listings', async ({ workspace }) => {
        workspace.write({
            'panel/manifest.json': SINGLE_HOST,
            'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
        });
        const files = ['panel/manifest.json', 'clipper/manifest.json'] as const;
        const context = { workspaceRoot: workspace.root, nxJsonConfiguration: {} };
        const createNodes = uxp.createNodes?.[1];
        const first = await createNodes?.(files, {}, context);

        const openSpy = vi.spyOn(fs, 'open');
        const readSpy = vi.spyOn(fs, 'readFile');
        const readdirSpy = vi.spyOn(fs, 'readdir');
        const second = await createNodes?.(files, {}, context);

        expect([first, second, openSpy.mock.calls.length, readSpy.mock.calls.length, readdirSpy.mock.calls.length]).toStrictEqual([first, first, 0, 0, 0]);
    });

    it.for([
        { case: 'source file edit under production input', base: { 'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.js"] } }' }, edited: { 'panel/main.js': 'export const main = 2;\n' }, changes: true },
        { case: 'spec file edit excluded by production input', base: { 'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.js"] } }' }, edited: { 'panel/main.spec.js': 'main();\n' }, changes: false },
        { case: 'spec file edit without production named input', base: { 'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }' }, edited: { 'panel/main.spec.js': 'main();\n' }, changes: true },
    ])('pack hash changes ($changes) on $case', async ({ base, edited, changes }, { workspace }) => {
        const files = {
            ...base,
            'panel/manifest.json': SINGLE_HOST,
            'panel/main.js': 'export const main = 1;\n',
            'panel/main.spec.js': 'main;\n',
        };
        const before = await workspace.hashed(await workspace.write(files).graph(uxp), 'com.example.panel', 'pack');
        const after = await workspace.hashed(await workspace.write(edited).graph(uxp), 'com.example.panel', 'pack');

        expect(before === after).toBe(!changes);
    });
});
