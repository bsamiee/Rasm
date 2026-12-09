import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, globSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { packageArchive } from '@rasm/nx/executors/package/executor';
import { Plugin } from '@rasm/nx/plugin';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Schema, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const PLUGIN = Plugin({
    name: 'pack-fixture',
    glob: '**/manifest.json',
    options: Schema.Struct({
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
    }),
    nodes: (_missed, context) => (file) => {
        const root = file.slice(0, -'/manifest.json'.length);
        const name = context.readProjectName(root);
        const outputPath = context.resolveOutput(context.options.outputPath, root, name);
        return {
            projects: {
                [root]: {
                    name,
                    targets: [context.pack(root, { name: `${name}.zip`, outputPath, dependsOn: [context.targetGlob('build')], metadata: { description: 'Writes deterministic archive' } })],
                },
            },
        };
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) =>
    Stream.make(readFileSync(join(workspace.root, archive))).pipe(
        Stream.pipeThroughChannel(Zip.decode()),
        Stream.map(({ header }) => header.path),
        Stream.runCollect,
        Effect.map((entries) => entries.toSorted()),
        Effect.runPromise,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('packageArchive and Plugin.pack', () => {
    it('writes a deterministic zip preserving Unix executable mode, excluding .map and earlier archives', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'app/project.json': '{ "name": "app" }',
                'app/dist/bin.sh': '#!/bin/sh\necho hi\n',
                'app/dist/index.js': 'export const a = 1;\n',
                'app/dist/index.js.map': '{}',
                'out/stale.zip': 'old',
            })
            .graph({});
        chmodSync(join(workspace.root, 'app/dist/bin.sh'), 0o755);

        await packageArchive({ source: 'app/dist', outputPath: 'out/app.zip' }, workspace.context({ graph, project: 'app', target: 'package' }));

        const entries = await listed(workspace, 'out/app.zip');
        const modes = execFileSync('unzip', ['-Z', join(workspace.root, 'out/app.zip')], { encoding: 'utf-8' });

        expect([existsSync(join(workspace.root, 'out/stale.zip')), existsSync(join(workspace.root, 'out/app.zip'))]).toStrictEqual([false, true]);
        expect(entries).toStrictEqual(['bin.sh', 'index.js']);
        expect(modes).toMatch(/rwxr-xr-x.*bin\.sh/u);
    });

    it('packs upstream build outputs instead of source, strips source maps, and replaces earlier archives while keeping unrelated files', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n',
                'ext/manifest.json': '{ "name": "ext" }',
                'ext/project.json': '{ "name": "ext", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/ext"] } } }',
                '.artifacts/vite/ext/manifest.json': '{ "name": "ext" }',
                '.artifacts/vite/ext/main.js': 'export const main = 1;\n',
                '.artifacts/vite/ext/main.js.map': '{}\n',
                '.artifacts/pack/ext/stale.zip': 'stale',
                '.artifacts/pack/ext/notes.txt': 'kept',
            })
            .graph(PLUGIN, { outputPath: '.artifacts/pack/{projectName}' });

        await workspace.execute(packageArchive, { graph, project: 'ext', target: 'pack' });
        const files = readdirSync(join(workspace.root, '.artifacts/pack/ext')).toSorted();

        expect(files).toStrictEqual(['ext.zip', 'notes.txt']);
        await expect(listed(workspace, '.artifacts/pack/ext/ext.zip')).resolves.toStrictEqual(['main.js', 'manifest.json']);
        expect([...workspace.cached({ graph, project: 'ext', target: 'pack' })]).toStrictEqual(['.artifacts/pack/ext/ext.zip']);
    });

    it('packs only files owned by the project when no build target writes outputs and another project is nested inside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n',
                'ext/manifest.json': '{ "name": "ext" }',
                'ext/scripts/main.js': 'export const main = 1;\n',
                'ext/nested/manifest.json': '{ "name": "nested" }',
                'ext/nested/index.html': '<!doctype html>\n',
            })
            .graph(PLUGIN, { outputPath: '.artifacts/pack/{projectName}' });

        await workspace.execute(packageArchive, { graph, project: 'ext', target: 'pack' });
        const archives = globSync('.artifacts/pack/ext/*.zip', { cwd: workspace.root });

        expect(archives).toStrictEqual(['.artifacts/pack/ext/ext.zip']);
        await expect(listed(workspace, archives[0] ?? '')).resolves.toStrictEqual(['manifest.json', 'scripts/main.js']);
    });

    it.for([
        { case: 'workspaceRoot-prefixed outputPath', options: { outputPath: '{workspaceRoot}/.artifacts/pack/{projectName}' }, expected: '.artifacts/pack/ext/ext.zip' },
        { case: 'default projectRoot outputPath', options: {}, expected: 'ext/ext.zip' },
    ])('resolves {workspaceRoot}-prefixed pack outputs cleanly for $case', async ({ options, expected }, { workspace }) => {
        const graph = await workspace.write({ 'ext/manifest.json': '{ "name": "ext" }', 'ext/main.js': 'export const main = 1;\n' }).graph(PLUGIN, options);

        await workspace.execute(packageArchive, { graph, project: 'ext', target: 'pack' });

        expect(graph.nodes['ext']?.data.targets?.['pack']?.outputs).toStrictEqual([`{workspaceRoot}/${expected}`]);
        expect([...workspace.cached({ graph, project: 'ext', target: 'pack' })]).toStrictEqual([expected]);
    });
});
