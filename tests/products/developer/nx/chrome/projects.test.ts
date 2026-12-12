import chrome from '@rasm/nx-chrome';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome discovery', () => {
    it.for([
        { case: 'web app manifest', file: 'site/manifest.json', text: '{ "name": "Site", "short_name": "Site", "start_url": "/", "display": "standalone" }' },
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
            fabricatedTags: (node?.tags ?? []).filter((tag) => /^(?:technology|os|host):/u.test(tag)),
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

        await expect(brokenManifest).rejects.toSatisfy(refused(/^clipper\/manifest\.json: undecodable/u));

        const badStore = workspace
            .write({
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
                'clipper/store.json': '{"category":"Tools","description":"Copies the current tab link","purpose":"Copy the current tab link","justifications":{},"data":["Web history"],"unknownKey":true}',
            })
            .graph(chrome);

        await expect(badStore).rejects.toSatisfy(refused(/^clipper\/store\.json: undecodable/u));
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

    it('wires pack and install solely to build--vite for hybrid Vite and emitting TypeScript extensions while keeping build* for non-hybrid and noEmit extensions', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'hybrid/manifest.json': '{ "manifest_version": 3, "name": "Hybrid", "version": "1.0.0" }',
                'hybrid/vite.config.ts': 'export default {};',
                'hybrid/tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.lib.json" }] }',
                'hybrid/tsconfig.lib.json': '{ "compilerOptions": { "composite": true, "emitDeclarationOnly": true, "outDir": "./dist" } }',
                'vite-no-emit/manifest.json': '{ "manifest_version": 3, "name": "ViteNoEmit", "version": "1.0.0" }',
                'vite-no-emit/vite.config.ts': 'export default {};',
                'vite-no-emit/tsconfig.json': '{ "compilerOptions": { "noEmit": true } }',
                'ts-only/manifest.json': '{ "manifest_version": 3, "name": "TsOnly", "version": "1.0.0" }',
                'ts-only/tsconfig.json': '{ "compilerOptions": { "composite": true, "outDir": "./dist" } }',
            })
            .graph(chrome);

        expect({
            hybridPack: graph.nodes['hybrid']?.data.targets?.['pack']?.dependsOn,
            hybridInstall: graph.nodes['hybrid']?.data.targets?.['install']?.dependsOn,
            viteNoEmitPack: graph.nodes['vite-no-emit']?.data.targets?.['pack']?.dependsOn,
            viteNoEmitInstall: graph.nodes['vite-no-emit']?.data.targets?.['install']?.dependsOn,
            tsOnlyPack: graph.nodes['ts-only']?.data.targets?.['pack']?.dependsOn,
            tsOnlyInstall: graph.nodes['ts-only']?.data.targets?.['install']?.dependsOn,
        }).toStrictEqual({
            hybridPack: ['build--vite'],
            hybridInstall: ['build--vite'],
            viteNoEmitPack: ['build{,--*}'],
            viteNoEmitInstall: ['build{,--*}'],
            tsOnlyPack: ['build{,--*}'],
            tsOnlyInstall: ['build{,--*}'],
        });
    });

    it('tracks tsconfig sources, Vite config globs, and installed tsconfig bases when hybrid emit status changes', async ({ workspace }) => {
        const initial = await workspace
            .write({
                'node_modules/@scope/base/package.json': '{ "name": "@scope/base", "exports": { "./tsconfig.json": "./tsconfig.json" } }',
                'node_modules/@scope/base/tsconfig.json': '{ "compilerOptions": { "noEmit": false, "outDir": "./dist" } }',
                'ext/manifest.json': '{ "manifest_version": 3, "name": "Ext", "version": "1.0.0" }',
                'ext/tsconfig.json': '{ "extends": "@scope/base/tsconfig.json" }',
            })
            .graph(chrome);
        const withVite = await workspace.write({ 'ext/vite.config.mts': 'export default {};' }).graph(chrome);
        const afterInstalledBaseNoEmit = await workspace.write({ 'node_modules/@scope/base/tsconfig.json': '{ "compilerOptions": { "noEmit": true } }' }).graph(chrome);
        const afterLocalEmitOverride = await workspace.write({ 'ext/tsconfig.json': '{ "extends": "@scope/base/tsconfig.json", "compilerOptions": { "noEmit": false, "emitDeclarationOnly": true } }' }).graph(chrome);

        expect({
            initial: initial.nodes['ext']?.data.targets?.['pack']?.dependsOn,
            withVite: withVite.nodes['ext']?.data.targets?.['pack']?.dependsOn,
            afterInstalledBaseNoEmit: afterInstalledBaseNoEmit.nodes['ext']?.data.targets?.['pack']?.dependsOn,
            afterLocalEmitOverride: afterLocalEmitOverride.nodes['ext']?.data.targets?.['pack']?.dependsOn,
        }).toStrictEqual({
            initial: ['build{,--*}'],
            withVite: ['build--vite'],
            afterInstalledBaseNoEmit: ['build{,--*}'],
            afterLocalEmitOverride: ['build--vite'],
        });
    });
});
