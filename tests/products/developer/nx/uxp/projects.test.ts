import uxp from '@rasm/nx-uxp';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Record, String } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const SINGLE_HOST = '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp discovery and hashing', () => {
    it('infers no project from Chrome Manifest V3 extension', async ({ workspace }) => {
        const graph = await workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph(uxp);

        expect(graph.nodes).toStrictEqual({});
    });

    it('infers collapsed targets, uxp + adobe metadata, bare release tag, and zero fabricated tags for single-host and multi-host UXP manifests', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'panel/manifest.json': SINGLE_HOST,
                'suite/manifest.json': '{ "manifestVersion": 6, "id": "com.example.suite", "name": "Suite", "version": "2.0.0", "main": "index.html", "host": [{ "app": "PS", "minVersion": "25.0.0" }, { "app": "ID", "minVersion": "20.0.0" }] }',
            })
            .graph(uxp);
        const { nxReleaseConfig } = await createNxReleaseConfig(graph, await createProjectFileMapUsingProjectGraph(graph), readNxJson(workspace.root).release);

        expect(
            Record.map(graph.nodes, ({ data: { root, metadata, tags = [], targets = {} } }) => ({
                root,
                metadata,
                released: tags.includes('release'),
                fabricatedTags: tags.filter(Predicate.or(String.startsWith('technology:'), Predicate.or(String.startsWith('os:'), String.startsWith('host:')))),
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

        await expect(broken).rejects.toSatisfy(refused(/^panel\/manifest\.json: undecodable/u));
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
        const before = await workspace.hashed({ graph: await workspace.write(files).graph(uxp), project: 'com.example.panel', target: 'pack' });
        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(uxp), project: 'com.example.panel', target: 'pack' });

        expect(before === after).toBe(!changes);
    });
});
