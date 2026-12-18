import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { attach } from '@rasm/nx/executors/attach/executor';
import { packageArchive } from '@rasm/nx/executors/package/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const SETTINGS = { outputPath: '.artifacts/chrome/{projectName}' };

const mediaSuite = (name: string) => `{"targets":{"pack":{"executor":"nx:noop","outputs":["{workspaceRoot}/.artifacts/playwright/${name}"]}}}`;

const DELIVERABLE = {
    '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n',
    'nx.json': '{"release":{"projects":["*"],"projectsRelationship":"independent"}}',
    'package.json': '{ "name": "repo", "private": true, "workspaces": ["clipper", "suites/*", "bench/*"] }',
    'clipper/package.json': '{ "name": "clipper" }',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
    'clipper/worker.js': 'chrome.runtime.id;\n',
    'suites/clipper/package.json': '{ "name": "test-clipper", "devDependencies": { "clipper": "workspace:*" } }',
    'suites/clipper/project.json': mediaSuite('test-clipper'),
    'suites/clipper/store.media.ts': 'export {};\n',
    'bench/clipper/package.json': '{ "name": "bench-clipper", "devDependencies": { "clipper": "workspace:*" } }',
    'bench/clipper/project.json': mediaSuite('bench-clipper'),
    'suites/other/package.json': '{ "name": "test-other" }',
    'suites/other/project.json': mediaSuite('test-other'),
    'suites/other/store.media.ts': 'export {};\n',
    '.artifacts/playwright/test-clipper/media/small-promo-tile.png': 'image',
    '.artifacts/playwright/test-clipper/media/screenshot-copy.png': 'image',
    '.artifacts/playwright/test-clipper/media/.last-run.json': '{}',
    '.artifacts/playwright/bench-clipper/media/ignored.png': 'image',
    '.artifacts/playwright/test-other/media/screenshot-other.png': 'image',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome discovery', () => {
    it.for([
        { case: 'Manifest V2 extension', file: 'legacy/manifest.json', text: '{ "manifest_version": 2, "name": "Legacy", "version": "1.0.0" }' },
        { case: 'Adobe UXP manifest', file: 'panel/manifest.json', text: '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }' },
    ])('infers no project from $case', async ({ file, text }, { workspace }) => {
        const graph = await workspace.write({ [file]: text }).graph(chrome);

        expect(graph.nodes).toStrictEqual({});
    });

    it('infers collapsed targets, chrome metadata, bare release tag, and zero fabricated tags for an MV3 extension', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
                'clipper/store.json': '{"category":"Tools","description":"Copies the current tab link","purpose":"Copy the current tab link","justifications":{},"data":["Web history"]}',
            })
            .graph(chrome);

        const node = graph.nodes['clipper']?.data;
        const { nxReleaseConfig } = await createNxReleaseConfig(graph, await createProjectFileMapUsingProjectGraph(graph), readNxJson(workspace.root).release);

        expect({
            root: node?.root,
            technologies: node?.metadata?.technologies,
            released: (node?.tags ?? []).includes('release'),
            fabricatedTags: (node?.tags ?? []).filter((tag) => /^(?:host|os|technology):/v.test(tag)),
            targets: Record.keys(node?.targets ?? {}).toSorted(),
            releaseProjects: Record.values(nxReleaseConfig?.groups ?? {})
                .flatMap(({ projects }) => projects)
                .toSorted(),
        }).toStrictEqual({ root: 'clipper', technologies: ['chrome'], released: true, fabricatedTags: [], targets: ['attach', 'clean', 'deploy', 'dry-run', 'install', 'nx-release-publish', 'pack'], releaseProjects: ['clipper'] });
    });

    it('keeps the name stated by a workspace package.json beside manifest.json', async ({ workspace }) => {
        const graph = await workspace
            .write({ 'package.json': '{ "name": "repo", "private": true, "workspaces": ["extensions/*"] }', 'extensions/clipper/package.json': '{ "name": "@scope/clipper", "private": true }', 'extensions/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' })
            .graph(chrome);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['@scope/clipper']);
        expect(graph.nodes['@scope/clipper']?.data.root).toBe('extensions/clipper');
    });

    it('refuses a malformed manifest.json or a store.json with excess properties', async ({ workspace }) => {
        const brokenManifest = workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3' }).graph(chrome);

        await expect(brokenManifest).rejects.toSatisfy(matchError(/^clipper\/manifest\.json: undecodable/v));

        const badStore = workspace
            .write({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }', 'clipper/store.json': '{"category":"Tools","description":"Copies the current tab link","purpose":"Copy the current tab link","justifications":{},"data":["Web history"],"unknownKey":true}' })
            .graph(chrome);

        await expect(badStore).rejects.toSatisfy(matchError(/^clipper\/store\.json: undecodable/v));
    });

    it('supports custom target names, credential, and publisher options', async ({ workspace }) => {
        const graph = await workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph(chrome, { packTargetName: 'zip', deployTargetName: 'store-deploy', dryRunTargetName: 'store-preview', credential: 'CUSTOM_CWS_TOKEN', publisher: 'CUSTOM_CWS_PUB' });

        const targets = graph.nodes['clipper']?.data.targets ?? {};

        expect(Record.keys(targets).toSorted()).toStrictEqual(['attach', 'clean', 'install', 'nx-release-publish', 'store-deploy', 'store-preview', 'zip']);
        expect(targets['store-preview']?.options).toMatchObject({ dryRun: true, outputsOf: 'store-deploy' });
        expect(targets['nx-release-publish']?.executor).toBe('@rasm/nx-chrome:publish');
        expect(targets['nx-release-publish']?.options).toStrictEqual({ credential: 'CUSTOM_CWS_TOKEN', publisher: 'CUSTOM_CWS_PUB', deployTarget: 'store-deploy' });
        expect(graph.nodes['clipper']?.data.release?.version?.versionActionsOptions).toStrictEqual({ credential: 'CUSTOM_CWS_TOKEN', publisher: 'CUSTOM_CWS_PUB' });
    });

    it('uploads the packed zip with visible files from dependent media suites and excludes dotfiles', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const ghScript = [`if [ "$1 $2" = "api graphql" ]; then`, `  printf '[{"data":{"repository":{"release":{"tagName":"clipper@1.2.4","releaseAssets":{"nodes":[]}}}}}]\n'`, `  exit 0`, `fi`, `printf '%s\\n' "$@" > "$(dirname "$0")/../gh.txt"`].join('\n');
        workspace.commands({ gh: ghScript });
        workspace
            .install(import.meta.resolve('@rasm/nx/package.json'))
            .write(DELIVERABLE)
            .committed('clipper@1.2.4');
        const graph = await workspace.graph(chrome);

        await workspace.execute(packageArchive, { graph, project: 'clipper', target: 'pack' });
        await attach({}, workspace.context({ graph, project: 'clipper', target: 'attach' }));

        expect(readFileSync(join(workspace.root, 'gh.txt'), 'utf-8').trim().split('\n')).toStrictEqual(['release', 'upload', 'clipper@1.2.4', '.artifacts/playwright/test-clipper/media/screenshot-copy.png', '.artifacts/playwright/test-clipper/media/small-promo-tile.png', 'clipper/clipper.zip']);
    });

    it('matches dependent media suites by package.json name when project.json renames the extension, skips non-media dependents, and resolves unregistered outputPath with folderName', async ({ workspace }) => {
        const renamed = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["clipper", "suites/*", "bench/*"] }',
                'clipper/package.json': '{ "name": "@scope/clipper" }',
                'clipper/project.json': '{ "name": "clipper-ext" }',
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
                'suites/clipper/package.json': '{ "name": "@scope/test-clipper", "devDependencies": { "@scope/clipper": "workspace:*" } }',
                'suites/clipper/project.json': '{ "name": "clipper-media", "targets": { "pack": { "executor": "nx:noop" } } }',
                'suites/clipper/store.media.ts': 'export {};\n',
                'bench/clipper/package.json': '{ "name": "@scope/bench-clipper", "devDependencies": { "@scope/clipper": "workspace:*" } }',
                'bench/clipper/project.json': '{ "name": "clipper-bench", "targets": { "pack": { "executor": "nx:noop" } } }',
                'standalone/package.json': '{ "name": "@scope/unregistered" }',
                'standalone/manifest.json': '{ "manifest_version": 3, "name": "Standalone", "version": "1.0.0" }',
            })
            .graph(chrome, SETTINGS);

        expect({ deployDependsOn: renamed.nodes['clipper-ext']?.data.targets?.['deploy']?.dependsOn, standaloneOutput: renamed.nodes['standalone']?.data.targets?.['pack']?.outputs }).toStrictEqual({
            deployDependsOn: ['pack', { projects: ['clipper-media'], target: 'pack' }],
            standaloneOutput: ['{workspaceRoot}/.artifacts/chrome/standalone/standalone.zip'],
        });
    });
});
