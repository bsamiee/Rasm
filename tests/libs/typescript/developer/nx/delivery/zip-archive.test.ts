import { chmodSync, readFileSync, utimesSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxRuntime } from '@rasm/nx/runtime';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

describe('ZipArchive.isFinished', () => {
    it.for([
        { file: 'out/app.zip', finished: true },
        { file: 'out/.app.zip', finished: false },
        { file: 'out/app.tgz', finished: false },
        { file: 'out/app.zip.part', finished: false },
        { file: 'out/zip', finished: false },
    ])('reads $file as finished ($finished)', ({ file, finished }) => {
        expect(ZipArchive.isFinished(file)).toBe(finished);
    });
});

describe('ZipArchive.read', () => {
    it.for([
        { member: 'nested/info.txt', read: 'packed', reason: undefined },
        { member: 'missing.txt', read: undefined, reason: /missing\.txt in .+bundle\.zip$/v },
        { member: 'nested', read: undefined, reason: /nested in .+bundle\.zip$/v },
    ])('reads $member', async ({ member, read, reason }, { workspace }) => {
        await workspace.zip('bundle.zip', { 'info.txt': 'basename decoy', 'nested/info.txt': 'packed', 'nested/missing.txt.bak': 'suffix decoy' });

        const outcome = await NxRuntime(ZipArchive.read(join(workspace.root, 'bundle.zip'), member))
            .then((bytes) => ({ read: new TextDecoder().decode(bytes), failed: false }))
            .catch((error: unknown) => ({ read: undefined, failed: reason !== undefined && matchError(reason)(error) }));

        expect(outcome).toStrictEqual({ read, failed: reason !== undefined });
    });

    it('refuses a file that is no archive, naming it', async ({ workspace }) => {
        workspace.write({ 'bundle.zip': 'plain text' });

        await expect(NxRuntime(ZipArchive.read(join(workspace.root, 'bundle.zip'), 'info.txt'))).rejects.toSatisfy(matchError(/bundle\.zip: /v));
    });
});

describe('ZipArchive.write', () => {
    it('writes each file under its entry name in name order with its mode, skipping folders, and the same bytes on every write', async ({ workspace }) => {
        const pathOf = (path: string) => join(workspace.root, path);
        workspace.write({ 'src/run.sh': '#!/bin/sh\n', 'src/lib/index.js': 'export {};\n' });
        chmodSync(pathOf('src/run.sh'), 0o751);
        chmodSync(pathOf('src/lib/index.js'), 0o640);

        const entries = [
            ['z/run.sh', pathOf('src/run.sh')],
            ['lib', pathOf('src/lib')],
            ['a/index.js', pathOf('src/lib/index.js')],
        ] as const;

        await NxRuntime(ZipArchive.write(pathOf('first.zip'), entries));
        utimesSync(pathOf('src/run.sh'), 1000, 1000);
        await NxRuntime(ZipArchive.write(pathOf('second.zip'), entries));
        await using zip = await ZipFile.open(pathOf('first.zip'));

        const archived = await Promise.all(
            [...zip.keys()].map(async (name) => {
                const entry = await zip.get(name);
                return [name, entry.mode & 0o777, new TextDecoder().decode(await entry.content())];
            }),
        );

        expect(archived).toStrictEqual([
            ['a/index.js', 0o640, 'export {};\n'],
            ['z/run.sh', 0o751, '#!/bin/sh\n'],
        ]);
        expect(readFileSync(pathOf('second.zip'))).toStrictEqual(readFileSync(pathOf('first.zip')));
    });
});
