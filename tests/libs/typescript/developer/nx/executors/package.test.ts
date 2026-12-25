import { chmodSync, readdirSync, readFileSync, utimesSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import { packageArchive } from '@rasm/nx/executors/package/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const BUILT = { build: { executor: 'nx:noop', outputs: ['{projectRoot}/dist'] } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const unpacked = async (archive: string) => {
    await using zip = await ZipFile.open(archive);
    return await Promise.all(
        [...zip.keys()].map(async (name) => {
            const entry = await zip.get(name);
            return [name, entry.mode & 0o777, new TextDecoder().decode(await entry.content())] as const;
        }),
    );
};

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('runPack', ({ workspace }) => async (files: Readonly<Record<string, string>>, options: object, targets: object = BUILT, project = '@scope/app') => {
    const graph = await workspace.write({ 'app/project.json': Formatter.formatJson({ name: project, targets: { ...targets, pack: { executor: 'nx:noop', dependsOn: Object.keys(targets), inputs: [{ dependentTasksOutputFiles: '**/*' }] } } }), ...files }).graph({});
    await packageArchive(options, workspace.context({ graph, project, target: 'pack' }));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('package executor', () => {
    test('writes each file of its source with its mode, leaving out source maps', async ({ workspace, runPack }) => {
        workspace.write({ 'app/dist/bin.sh': '#!/bin/sh\n', 'app/dist/lib/index.js': 'export {};\n', 'app/dist/lib/index.js.map': '{}' });
        chmodSync(join(workspace.root, 'app/dist/bin.sh'), 0o751);
        chmodSync(join(workspace.root, 'app/dist/lib/index.js'), 0o640);

        await runPack({}, { outputPath: 'out/app.zip' });

        await expect(unpacked(join(workspace.root, 'out/app.zip'))).resolves.toStrictEqual([
            ['bin.sh', 0o751, '#!/bin/sh\n'],
            ['lib/index.js', 0o640, 'export {};\n'],
        ]);
    });

    test('retires earlier archives after publishing a replacement', async ({ workspace, runPack }) => {
        await expect(runPack({ 'out/stale.zip': 'stale', 'out/notes.txt': 'kept' }, { outputPath: 'out' })).rejects.toThrow('dependentTasksOutputFiles of @scope/app:pack from @scope/app:build');
        expect(readdirSync(join(workspace.root, 'out')).toSorted()).toStrictEqual(['notes.txt', 'stale.zip']);

        await runPack({ 'app/dist/index.js': '' }, { outputPath: 'out' });

        expect(readdirSync(join(workspace.root, 'out')).toSorted()).toStrictEqual(['notes.txt', 'scope-app.zip']);
    });

    test('writes the same bytes again once the times of its sources change', async ({ workspace, runPack }) => {
        await runPack({ 'app/dist/a.js': 'a', 'app/dist/b.js': 'b' }, { outputPath: 'out/app.zip' });
        const first = readFileSync(join(workspace.root, 'out/app.zip'));
        utimesSync(join(workspace.root, 'app/dist/a.js'), 1000, 1000);

        await runPack({}, { outputPath: 'out/app.zip' });

        expect(readFileSync(join(workspace.root, 'out/app.zip'))).toStrictEqual(first);
    });

    test('writes the outputs of the build it depends on, relative to the folder they share', async ({ workspace, runPack }) => {
        await runPack({ '.artifacts/app/main.js': 'main', '.artifacts/app/assets/logo.svg': 'logo', '.artifacts/app/main.js.map': '{}', 'app/source.ts': 'source' }, { outputPath: 'out' }, { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/.artifacts/app'] } });

        await expect(unpacked(join(workspace.root, 'out/scope-app.zip'))).resolves.toStrictEqual([
            ['assets/logo.svg', expect.any(Number), 'logo'],
            ['main.js', expect.any(Number), 'main'],
        ]);
    });

    test('writes the files of the project and none of a project nested in it where nothing is built', async ({ workspace, runPack }) => {
        await runPack({ 'app/scripts/main.js': 'main', 'app/nested/project.json': '{ "name": "nested" }', 'app/nested/index.js': 'nested' }, { outputPath: 'out' }, {});

        await expect(unpacked(join(workspace.root, 'out/scope-app.zip')).then((entries) => entries.map(([name]) => name))).resolves.toStrictEqual(['project.json', 'scripts/main.js']);
    });

    test.for([
        { options: { source: 'app/dist' }, entries: ['.hidden/a.js', 'main.js', 'notes.md'] },
        { options: { source: 'app/dist/main.js' }, entries: ['main.js'] },
        { options: { source: 'app/dist', exclude: ['**/*.md', '.hidden/**'] }, entries: ['main.js', 'main.js.map'] },
    ])('writes $entries given $options', async ({ options, entries }, { workspace, runPack }) => {
        await runPack({ 'app/dist/main.js': '', 'app/dist/main.js.map': '{}', 'app/dist/notes.md': '', 'app/dist/.hidden/a.js': '', 'app/dist/earlier.zip': '' }, { outputPath: 'out/app.zip', ...options }, {});

        await expect(unpacked(join(workspace.root, 'out/app.zip')).then((held) => held.map(([name]) => name))).resolves.toStrictEqual(entries);
    });

    test.for([
        { options: { outputPath: 'out' }, archive: 'scope-app.zip' },
        { project: 'Acme.Tool', options: { outputPath: 'out' }, archive: 'Acme.Tool.zip' },
        { options: { outputPath: 'out/given.zip' }, archive: 'given.zip' },
        { options: { outputPath: 'out', name: 'bundle' }, archive: 'bundle.zip' },
        { options: { outputPath: 'out', name: 'bundle.crx' }, archive: 'bundle.crx' },
    ])('names the archive $archive given $options', async ({ project, options, archive }, { workspace, runPack }) => {
        await runPack({ 'app/dist/index.js': '' }, { ...options }, BUILT, project);

        expect(readdirSync(join(workspace.root, 'out'))).toStrictEqual([archive]);
    });
});
