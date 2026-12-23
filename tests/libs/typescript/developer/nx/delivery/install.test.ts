import { chmodSync, readdirSync, readFileSync, readlinkSync, rmSync, statSync, symlinkSync } from 'node:fs';
import { join, sep } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { Runtime } from '@rasm/nx/runtime';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Cause, Effect, Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('installed', ({ workspace }) => {
    const at = (path: string) => join(workspace.root, path);
    return {
        at,
        read: (folder: string) => Record.fromEntries([...workspace.files()].filter((file) => file.startsWith(`${folder}${sep}`)).map((file) => [file.slice(folder.length + 1), readFileSync(at(file), 'utf-8')] as const)),
        run: (pairs: readonly (readonly [from: string | undefined, to: string])[], prepare?: (staged: string) => Effect.Effect<unknown, Error>) =>
            Runtime(install(pairs, prepare))
                .then(() => undefined)
                .catch((error: unknown) => error),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('install', () => {
    test('replaces a file with its source, keeping the mode of the source', async ({ workspace, installed: { at, run } }) => {
        workspace.write({ 'src/tool.sh': '#!/bin/sh\necho 2\n', 'dest/tool.sh': '#!/bin/sh\necho 1\n' });
        chmodSync(at('src/tool.sh'), 0o751);

        const failure = await run([[at('src/tool.sh'), at('dest/tool.sh')]]);

        expect([failure, readFileSync(at('dest/tool.sh'), 'utf-8'), statSync(at('dest/tool.sh')).mode & 0o777]).toStrictEqual([undefined, '#!/bin/sh\necho 2\n', 0o751]);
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
        ]);

        expect([failure, read('dest')]).toStrictEqual([undefined, { 'other.txt': 'other' }]);
    });

    test.for([
        { case: 'an empty destination', pairs: (at: (path: string) => string) => [[at('src/app'), '']] as const, reason: /nonempty install paths/v },
        { case: 'the filesystem root as destination', pairs: (at: (path: string) => string) => [[at('src/app'), '/']] as const, reason: /nonempty install paths/v },
        { case: 'a destination holding NUL', pairs: (at: (path: string) => string) => [[at('src/app'), at('dest/a\0b')]] as const, reason: /nonempty install paths/v },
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
        { case: 'its preparation removes the staged copy', prepare: (staged: string) => Effect.sync(() => rmSync(staged, { recursive: true })), reason: /artifact is missing/v },
    ])('keeps the previous install and no staging folder where $case', async ({ prepare, reason }, { workspace, installed: { at, read, run } }) => {
        workspace.write({ 'src/app/kept.txt': 'new', 'dest/app/kept.txt': 'old' });

        const failure = await run([[at('src/app'), at('dest/app')]], prepare);

        expect([matchError(reason)(failure), read('dest'), readdirSync(at('dest'))]).toStrictEqual([true, { 'app/kept.txt': 'old' }, ['app']]);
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
