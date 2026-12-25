import { execFileSync } from 'node:child_process';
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
    const at = (path: string) => join(workspace.root, path);
    return {
        at,
        read: (folder: string) => Record.fromEntries([...workspace.files()].filter((file) => file.startsWith(`${folder}${sep}`)).map((file) => [file.slice(folder.length + 1), readFileSync(at(file), 'utf-8')] as const)),
        run: (pairs: readonly (readonly [from: string | undefined, to: string])[], prepare?: (staged: string, to: string) => Effect.Effect<unknown, Error, NxRuntime['Services']>) =>
            NxRuntime(install(pairs, prepare))
                .then(() => undefined)
                .catch((error: unknown) => error),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('install', () => {
    test('replaces a file with its source, keeping the mode of the source', async ({ workspace, installed: { at, run } }) => {
        workspace.write({ 'src/tool.sh': '#!/bin/sh\necho 2\n', 'dest/tool.sh': '#!/bin/sh\necho 1\n' });
        chmodSync(at('src/tool.sh'), 0o551);

        const failure = await run([[at('src/tool.sh'), at('dest/tool.sh')]]);

        expect([failure, readFileSync(at('dest/tool.sh'), 'utf-8'), statSync(at('dest/tool.sh')).mode & 0o777]).toStrictEqual([undefined, '#!/bin/sh\necho 2\n', 0o551]);
    });

    test.for(['previous', 'next', '.gitignore'])('replaces a file named %s, which its own staging folder holds too, and leaves no folder behind', async (name, { workspace, installed: { at, read, run } }) => {
        workspace.write({ [`src/${name}`]: 'new', [`dest/${name}`]: 'old' });

        const failure = await run([[at(`src/${name}`), at(`dest/${name}`)]]);

        expect([failure, read('dest'), readdirSync(at('dest'))]).toStrictEqual([undefined, { [name]: 'new' }, [name]]);
    });

    test('opens every file of the copy to edits where its preparation asks for it, leaving the source sealed', async ({ workspace, installed: { at, run } }) => {
        workspace.write({ 'src/app/sealed.txt': 'sealed' });
        chmodSync(at('src/app/sealed.txt'), 0o444);

        const failure = await run([[at('src/app'), at('dest/app')]], install.writable);

        expect([failure, ...['dest', 'src'].map((side) => statSync(at(`${side}/app/sealed.txt`)).mode & 0o777)]).toStrictEqual([undefined, 0o644, 0o444]);
    });

    test('replaces a folder with its source, keeping no file only the previous install held', async ({ workspace, installed: { at, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'src/app/added/one.txt': 'one', 'dest/app/kept.txt': 'old', 'dest/app/obsolete.txt': 'old' });

        const failure = await run([[at('src/app'), at('dest/app')]]);

        expect([failure, read('dest/app')]).toStrictEqual([undefined, { 'added/one.txt': 'one', 'kept.txt': 'new' }]);
    });

    test('publishes a read-only tree with the links it holds, its folders writable', async ({ workspace, installed: { at, read, run }, onTestFinished }) => {
        workspace.write({ 'src/app/lib/one.txt': 'one', 'dest/app/kept.txt': 'old' });
        symlinkSync('lib/one.txt', at('src/app/current'));
        symlinkSync('one.txt', at('src/app/lib/latest'));
        const folders = ['src/app/lib', 'src/app'];
        folders.forEach((folder) => chmodSync(at(folder), 0o555));
        onTestFinished(() => folders.toReversed().forEach((folder) => chmodSync(at(folder), 0o755)));

        const failure = await run([[at('src/app'), at('dest/app')]]);

        expect([failure, read('dest/app'), ['current', 'lib/latest'].map((link) => readlinkSync(at(`dest/app/${link}`))), statSync(at('dest/app/lib')).mode & 0o777]).toStrictEqual([undefined, { 'lib/one.txt': 'one' }, ['lib/one.txt', 'one.txt'], 0o755]);
    });

    test('removes an install whose source is absent and leaves a missing one absent', async ({ workspace, installed: { at, read, run } }) => {
        workspace.write({ 'dest/app/kept.txt': 'old', 'dest/other.txt': 'other' });

        const failure = await run([
            [undefined, at('dest/app')],
            [undefined, at('dest/never')],
            [undefined, at('absent/app')],
        ]);

        expect([failure, read('dest'), existsSync(at('absent'))]).toStrictEqual([undefined, { 'other.txt': 'other' }, false]);
    });

    test.for([
        { case: 'a source inside its destination', pairs: (at: (path: string) => string) => [[at('dest/app/inner'), at('dest/app')]] as const, reason: /overlaps a source or another destination/v },
        { case: 'a destination inside its source', pairs: (at: (path: string) => string) => [[at('src/app'), at('src/app/copy')]] as const, reason: /overlaps a source or another destination/v },
        {
            case: 'two destinations, one inside the other',
            pairs: (at: (path: string) => string) =>
                [
                    [at('src/app'), at('dest/app')],
                    [at('src/app/kept.txt'), at('dest/app/kept.txt')],
                ] as const,
            reason: /overlaps a source or another destination/v,
        },
    ])('refuses $case and changes nothing', async ({ pairs, reason }, { workspace, installed: { at, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'dest/app/kept.txt': 'old', 'dest/app/inner/file.txt': 'inner' });

        const failure = await run(pairs(at));

        expect([matchError(reason)(failure), read('dest'), read('src')]).toStrictEqual([true, { 'app/inner/file.txt': 'inner', 'app/kept.txt': 'old' }, { 'app/kept.txt': 'new' }]);
    });

    test.for([
        { case: 'its preparation fails', prepare: () => Effect.fail(new Cause.UnknownError(undefined, 'preparation refused')), reason: /^preparation refused$/v },
        { case: 'its preparation removes the staged copy', prepare: (staged: string) => Effect.sync(() => rmSync(staged, { recursive: true })), reason: /lstat/v },
    ])('keeps the previous install and no staging folder where $case', async ({ prepare, reason }, { workspace, installed: { at, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'dest/app/kept.txt': 'old' });

        const failure = await run([[at('src/app'), at('dest/app')]], prepare);

        expect([matchError(reason)(failure), read('dest'), readdirSync(at('dest'))]).toStrictEqual([true, { 'app/kept.txt': 'old' }, ['app']]);
    });

    test('restores what it replaced and removed where a later destination refuses its install', async ({ workspace, installed: { at, read, run }, onTestFinished }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'src/added.txt': 'new', 'src/last.txt': 'new', 'dest/app/kept.txt': 'old', 'dest/retired.txt': 'old', 'sealed/last.txt': 'old' });
        onTestFinished(() => chmodSync(at('sealed'), 0o755));

        const failure = await run(
            [
                [at('src/app'), at('dest/app')],
                [at('src/added.txt'), at('dest/added.txt')],
                [undefined, at('dest/retired.txt')],
                [at('src/last.txt'), at('sealed/last.txt')],
            ],
            (_, to) => Effect.sync(() => (to === at('sealed/last.txt') ? chmodSync(at('sealed'), 0o555) : undefined)),
        );

        expect([matchError(/sealed/v)(failure), read('dest'), readFileSync(at('sealed/last.txt'), 'utf-8')]).toStrictEqual([true, { 'app/kept.txt': 'old', 'retired.txt': 'old' }, 'old']);
    });

    test('removes the staging folders of ended installs, leaving those of running ones and one holding what could not be restored', async ({ workspace, installed: { at, run } }) => {
        const ended = execFileSync(execPath, ['--print', 'process.pid'], { encoding: 'utf-8' }).trim();
        const [abandoned, running, foreign, retained] = [`${ended}-a`, `${pid}-b`, '1-c', `${ended}-d`].map((name) => `.nx-install-${name}`);
        workspace.write({ 'src/tool.txt': 'new', [`dest/${abandoned}/.gitignore`]: '*', [`dest/${running}/.gitignore`]: '*', [`dest/${foreign}/.gitignore`]: '*', [`dest/${retained}/previous`]: 'old' });

        const failure = await run([[at('src/tool.txt'), at('dest/tool.txt')]]);

        expect([failure, new Set(readdirSync(at('dest')))]).toStrictEqual([undefined, new Set([running, foreign, retained, 'tool.txt'])]);
    });

    test('waits for installs of its own workspace alone, where one process works on two', async ({ scratch, workspace, installed: { at, read } }) => {
        const other = scratch('other-');
        workspace.write({ 'src/tool.txt': 'new', 'dest/tool.txt': 'old' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', '.nx/workspace-data');

        const finished = await NxRuntime(
            Effect.gen(function* () {
                yield* NxRuntime.lock(NxWorkspace.dataDirectory(other, 'install.lock'));
                yield* Effect.provideService(install([[at('src/tool.txt'), at('dest/tool.txt')]]), NxWorkspace.Current, workspace.root);
                const held = Effect.provideService(install([[at('src/tool.txt'), at('dest/other.txt')]]), NxWorkspace.Current, other);
                return yield* Effect.timeoutOption(held, '500 millis');
            }).pipe(Effect.scoped),
        );

        expect([Option.isNone(finished), read('dest'), existsSync(NxWorkspace.dataDirectory(workspace.root, 'install.lock'))]).toStrictEqual([true, { 'tool.txt': 'new' }, true]);
    });

    test('leaves one whole source installed after two installs into one destination at once', async ({ workspace, installed: { at, read, run } }) => {
        workspace.write({ 'first/a.txt': 'first', 'first/b.txt': 'first', 'second/a.txt': 'second', 'second/c.txt': 'second', 'dest/app/old.txt': 'old' });

        const failures = await Promise.all([run([[at('first'), at('dest/app')]]), run([[at('second'), at('dest/app')]])]);

        const first = { 'a.txt': 'first', 'b.txt': 'first' };
        const second = { 'a.txt': 'second', 'c.txt': 'second' };

        expect(failures).toStrictEqual([undefined, undefined]);
        expect([first, second]).toContainEqual(read('dest/app'));
        expect([read('first'), read('second')]).toStrictEqual([first, second]);
    });
});
