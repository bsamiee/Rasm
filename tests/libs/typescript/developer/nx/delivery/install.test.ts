import { chmodSync, existsSync, readdirSync, readFileSync, readlinkSync, rmSync, statSync, symlinkSync } from 'node:fs';
import { join, sep } from 'node:path';
import { execPath, pid } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Cause, Effect, Option, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('installed', ({ workspace }) => {
    const pathOf = (path: string) => join(workspace.root, path);
    return {
        pathOf,
        read: (folder: string) => Record.fromEntries([...workspace.files()].filter((file) => file.startsWith(`${folder}${sep}`)).map((file) => [file.slice(folder.length + 1), readFileSync(pathOf(file), 'utf-8')] as const)),
        run: (pairs: readonly (readonly [from: string | undefined, to: string])[], prepare?: (staged: string, to: string) => Effect.Effect<unknown, Error, NxRuntime['Services']>) =>
            NxRuntime(install(pairs, prepare))
                .then(() => undefined)
                .catch((error: unknown) => error),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('install', () => {
    test('replaces a file with its source, keeping the mode of the source', async ({ workspace, installed: { pathOf, run } }) => {
        workspace.write({ 'src/tool.sh': '#!/bin/sh\necho 2\n', 'dest/tool.sh': '#!/bin/sh\necho 1\n' });
        chmodSync(pathOf('src/tool.sh'), 0o551);

        const failure = await run([[pathOf('src/tool.sh'), pathOf('dest/tool.sh')]]);

        expect([failure, readFileSync(pathOf('dest/tool.sh'), 'utf-8'), statSync(pathOf('dest/tool.sh')).mode & 0o777]).toStrictEqual([undefined, '#!/bin/sh\necho 2\n', 0o551]);
    });

    test.for(['previous', 'next'])('replaces a file named %s, which its own staging folder holds too, and leaves no folder behind', async (name, { workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ [`src/${name}`]: 'new', [`dest/${name}`]: 'old' });

        const failure = await run([[pathOf(`src/${name}`), pathOf(`dest/${name}`)]]);

        expect([failure, read('dest'), readdirSync(pathOf('dest'))]).toStrictEqual([undefined, { [name]: 'new' }, [name]]);
    });

    test('opens every file of the copy to edits where its preparation asks for it, leaving the source sealed', async ({ workspace, installed: { pathOf, run } }) => {
        workspace.write({ 'src/app/sealed.txt': 'sealed' });
        chmodSync(pathOf('src/app/sealed.txt'), 0o444);

        const failure = await run([[pathOf('src/app'), pathOf('dest/app')]], install.writable);

        expect([failure, ...['dest', 'src'].map((side) => statSync(pathOf(`${side}/app/sealed.txt`)).mode & 0o777)]).toStrictEqual([undefined, 0o644, 0o444]);
    });

    test('replaces a folder with its source, keeping no file only the previous install held', async ({ workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'src/app/added/one.txt': 'one', 'dest/app/kept.txt': 'old', 'dest/app/obsolete.txt': 'old' });

        const failure = await run([[pathOf('src/app'), pathOf('dest/app')]]);

        expect([failure, read('dest/app')]).toStrictEqual([undefined, { 'added/one.txt': 'one', 'kept.txt': 'new' }]);
    });

    test('publishes a read-only tree with the links it holds, its folders writable', async ({ workspace, installed: { pathOf, read, run }, onTestFinished }) => {
        workspace.write({ 'src/app/lib/one.txt': 'one', 'dest/app/kept.txt': 'old' });
        symlinkSync('lib/one.txt', pathOf('src/app/current'));
        symlinkSync('one.txt', pathOf('src/app/lib/latest'));
        const folders = ['src/app/lib', 'src/app'];
        folders.forEach((folder) => chmodSync(pathOf(folder), 0o555));
        onTestFinished(() => folders.toReversed().forEach((folder) => chmodSync(pathOf(folder), 0o755)));

        const failure = await run([[pathOf('src/app'), pathOf('dest/app')]]);

        expect([failure, read('dest/app'), ['current', 'lib/latest'].map((link) => readlinkSync(pathOf(`dest/app/${link}`))), statSync(pathOf('dest/app/lib')).mode & 0o777]).toStrictEqual([undefined, { 'lib/one.txt': 'one' }, ['lib/one.txt', 'one.txt'], 0o755]);
    });

    test('removes an install whose source is absent and leaves a missing one absent', async ({ workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ 'dest/app/kept.txt': 'old', 'dest/other.txt': 'other' });

        const failure = await run([
            [undefined, pathOf('dest/app')],
            [undefined, pathOf('dest/never')],
            [undefined, pathOf('absent/app')],
        ]);

        expect([failure, read('dest'), existsSync(pathOf('absent'))]).toStrictEqual([undefined, { 'other.txt': 'other' }, false]);
    });

    test.for([
        { case: 'a source inside its destination', pairs: (pathOf: (path: string) => string) => [[pathOf('dest/app/inner'), pathOf('dest/app')]] as const, reason: /overlaps a source or another destination/v },
        { case: 'a destination inside its source', pairs: (pathOf: (path: string) => string) => [[pathOf('src/app'), pathOf('src/app/copy')]] as const, reason: /overlaps a source or another destination/v },
        {
            case: 'two destinations, one inside the other',
            pairs: (pathOf: (path: string) => string) =>
                [
                    [pathOf('src/app'), pathOf('dest/app')],
                    [pathOf('src/app/kept.txt'), pathOf('dest/app/kept.txt')],
                ] as const,
            reason: /overlaps a source or another destination/v,
        },
    ])('refuses $case and changes nothing', async ({ pairs, reason }, { workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'dest/app/kept.txt': 'old', 'dest/app/inner/file.txt': 'inner' });

        const failure = await run(pairs(pathOf));

        expect([matchError(reason)(failure), read('dest'), read('src')]).toStrictEqual([true, { 'app/inner/file.txt': 'inner', 'app/kept.txt': 'old' }, { 'app/kept.txt': 'new' }]);
    });

    test.for([
        { case: 'its preparation fails', prepare: () => Effect.fail(new Cause.UnknownError(undefined, 'preparation refused')), reason: /^preparation refused$/v },
        { case: 'its preparation removes the staged copy', prepare: (staged: string) => Effect.sync(() => rmSync(staged, { recursive: true })), reason: /lstat/v },
    ])('keeps the previous install and no staging folder where $case', async ({ prepare, reason }, { workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'dest/app/kept.txt': 'old' });

        const failure = await run([[pathOf('src/app'), pathOf('dest/app')]], prepare);

        expect([matchError(reason)(failure), read('dest'), readdirSync(pathOf('dest'))]).toStrictEqual([true, { 'app/kept.txt': 'old' }, ['app']]);
    });

    test('restores replaced files, removed files and relative links when a later destination refuses its install', async ({ workspace, installed: { pathOf, read, run }, onTestFinished }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'src/added.txt': 'new', 'src/last.txt': 'new', 'dest/app/kept.txt': 'old', 'dest/retired.txt': 'old', 'sealed/last.txt': 'old' });
        symlinkSync('app/kept.txt', pathOf('dest/current'));
        onTestFinished(() => chmodSync(pathOf('sealed'), 0o755));

        const failure = await run(
            [
                [pathOf('src/app'), pathOf('dest/app')],
                [pathOf('src/added.txt'), pathOf('dest/added.txt')],
                [undefined, pathOf('dest/retired.txt')],
                [undefined, pathOf('dest/current')],
                [pathOf('src/last.txt'), pathOf('sealed/last.txt')],
            ],
            (_, to) => Effect.sync(() => (to === pathOf('sealed/last.txt') ? chmodSync(pathOf('sealed'), 0o555) : undefined)),
        );

        expect([matchError(/sealed/v)(failure), read('dest'), readlinkSync(pathOf('dest/current')), readFileSync(pathOf('sealed/last.txt'), 'utf-8')]).toStrictEqual([true, { 'app/kept.txt': 'old', 'retired.txt': 'old' }, 'app/kept.txt', 'old']);
    });

    test('removes the staging folders of ended installs, leaving those of running ones and one holding what could not be restored', async ({ workspace, installed: { pathOf, run } }) => {
        const { text } = await workspace.run(execPath, ['--print', 'process.pid']);
        const [abandoned, running, foreign, retained] = [`${text}-a`, `${pid}-b`, '1-c', `${text}-d`].map((name) => `.nx-install-${name}`);
        workspace.write({ 'src/tool.txt': 'new', [`dest/${abandoned}/next/tool.txt`]: 'new', [`dest/${running}/next/tool.txt`]: 'new', [`dest/${foreign}/next/tool.txt`]: 'new', [`dest/${retained}/previous`]: 'old' });

        const failure = await run([[pathOf('src/tool.txt'), pathOf('dest/tool.txt')]]);

        expect([failure, new Set(readdirSync(pathOf('dest')))]).toStrictEqual([undefined, new Set([running, foreign, retained, 'tool.txt'])]);
    });

    test('waits for installs of its own workspace alone, where one process works on two', async ({ scratch, workspace, installed: { pathOf, read } }) => {
        const other = scratch('other-');
        workspace.write({ 'src/tool.txt': 'new', 'dest/tool.txt': 'old' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', '.nx/workspace-data');

        const finished = await NxRuntime(
            Effect.gen(function* () {
                yield* NxRuntime.lock(NxWorkspace.dataDirectory(other, 'install.lock'));
                yield* Effect.provideService(install([[pathOf('src/tool.txt'), pathOf('dest/tool.txt')]]), NxWorkspace.Current, workspace.root);
                const waitingInstall = Effect.provideService(install([[pathOf('src/tool.txt'), pathOf('dest/other.txt')]]), NxWorkspace.Current, other);
                return yield* Effect.timeoutOption(waitingInstall, '500 millis');
            }).pipe(Effect.scoped),
        );

        expect([Option.isNone(finished), read('dest'), existsSync(NxWorkspace.dataDirectory(workspace.root, 'install.lock'))]).toStrictEqual([true, { 'tool.txt': 'new' }, true]);
    });

    test('leaves one whole source installed after two installs into one destination at once', async ({ workspace, installed: { pathOf, read, run } }) => {
        workspace.write({ 'first/a.txt': 'first', 'first/b.txt': 'first', 'second/a.txt': 'second', 'second/c.txt': 'second', 'dest/app/old.txt': 'old' });

        const failures = await Promise.all([run([[pathOf('first'), pathOf('dest/app')]]), run([[pathOf('second'), pathOf('dest/app')]])]);

        const first = { 'a.txt': 'first', 'b.txt': 'first' };
        const second = { 'a.txt': 'second', 'c.txt': 'second' };

        expect(failures).toStrictEqual([undefined, undefined]);
        expect([first, second]).toContainEqual(read('dest/app'));
        expect([read('first'), read('second')]).toStrictEqual([first, second]);
    });
});
