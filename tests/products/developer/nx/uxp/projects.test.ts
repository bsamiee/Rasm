import uxp from '@rasm/nx-uxp';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Predicate, Record, String } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const SINGLE_HOST = '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp discovery', () => {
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
            'com.example.panel': { root: 'panel', metadata: { technologies: ['uxp'], host: 'adobe', platforms: ['darwin', 'win32'] }, released: true, fabricatedTags: [], targets: ['attach', 'clean', 'install', 'pack', 'serve'] },
            'com.example.suite': { root: 'suite', metadata: { technologies: ['uxp'], host: 'adobe', platforms: ['darwin', 'win32'] }, released: true, fabricatedTags: [], targets: ['attach', 'clean', 'install', 'pack', 'serve'] },
        });
        expect(
            Record.values(nxReleaseConfig?.groups ?? {})
                .flatMap(({ projects }) => projects)
                .toSorted(),
        ).toStrictEqual(['com.example.panel', 'com.example.suite']);
    });

    it('keeps the name stated by a workspace package.json beside manifest.json', async ({ workspace }) => {
        const graph = await workspace.write({ 'package.json': '{ "name": "repo", "private": true, "workspaces": ["plugins/*"] }', 'plugins/panel/package.json': '{ "name": "@scope/panel", "private": true }', 'plugins/panel/manifest.json': SINGLE_HOST }).graph(uxp);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['@scope/panel']);
        expect(graph.nodes['@scope/panel']?.data.root).toBe('plugins/panel');
    });

    it('refuses a malformed UXP manifest naming the file', async ({ workspace }) => {
        const broken = workspace.write({ 'panel/manifest.json': '{ "manifestVersion": 5, "host": {} }' }).graph(uxp);

        await expect(broken).rejects.toSatisfy(matchError(/^panel\/manifest\.json: undecodable/v));
    });

    it('installs after build without packing into .ccx', async ({ workspace }) => {
        const graph = await workspace
            .write({ '.gitignore': '.artifacts\n', 'panel/manifest.json': SINGLE_HOST, 'panel/main.js': 'module.exports = 1;\n', 'panel/project.json': '{ "name": "com.example.panel", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/panel"] } } }' })
            .graph(uxp);
        const { dependencies } = createTaskGraph(graph, {}, ['com.example.panel'], ['install'], undefined, {});

        expect(dependencies['com.example.panel:install']?.map(({ id }) => id)).toStrictEqual(['com.example.panel:build']);
    });
});
