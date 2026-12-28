import { cp, mkdir, readdir } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { systemError } from '@rasm/errors/system-error';
import { Effect, FileSystem } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('systemError', (suite) => {
    suite.effect.each([
        { name: 'an absent directory', entry: 'missing', fail: readdir, expected: 'NotFound' },
        { name: 'a file opened as a directory', entry: process.execPath, fail: readdir, expected: 'BadResource' },
        { name: 'an overlong directory component', entry: 'a'.repeat(4096), fail: readdir, expected: 'BadResource' },
        { name: 'a missing ES module', entry: 'missing.mjs', fail: (path: string) => import(pathToFileURL(path).href), expected: 'NotFound' },
        { name: 'a missing CommonJS module', entry: 'missing.cjs', fail: (path: string) => Promise.try(() => createRequire(import.meta.url).resolve(path)), expected: 'NotFound' },
        { name: 'an existing directory', entry: '.', fail: mkdir, expected: 'AlreadyExists' },
        { name: 'a copy onto itself', entry: '.', fail: (path: string) => cp(path, path), expected: 'BadResource' },
    ] as const)(
        'prefers $expected from $name over a supplied errno and preserves the cause',
        Effect.fnUntraced(function* ({ entry, fail, expected }) {
            const path = resolve(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), entry);
            const rejected = yield* Effect.tryPromise({ try: (): Promise<unknown> => fail(path), catch: (cause) => ({ cause }) }).pipe(Effect.asVoid, Effect.flip);
            const details = { module: 'FileSystem', method: fail.name, pathOrDescriptor: path, description: 'operation failed' };
            const error = systemError({ ...details, code: 'EACCES' })(rejected.cause);
            assert.include(error.reason, { ...details, _tag: expected });
            assert.strictEqual(error.cause, rejected.cause);
        }),
    );

    suite.effect(
        'reports a reaped process as missing',
        Effect.fnUntraced(function* () {
            const child = yield* ChildProcess.make(process.execPath, ['-e', '']);
            yield* child.exitStatus;
            const details = { module: 'Process', method: 'signal', syscall: 'kill', pathOrDescriptor: child.pid };
            const error = yield* Effect.flip(Effect.try({ try: () => process.kill(child.pid, 0), catch: systemError(details) }));
            assert.include(error.reason, { ...details, _tag: 'NotFound' });
        }),
    );

    suite.each([
        { name: 'maps EWOULDBLOCK supplied without a cause', code: 'EWOULDBLOCK', cause: undefined, expected: 'WouldBlock' },
        { name: 'prefers the direct errno to nested and supplied codes', code: 'ENOENT', cause: { code: 'EPERM', info: { code: 'EEXIST' } }, expected: 'PermissionDenied' },
        { name: 'uses the supplied errno for an unmapped code', code: 'ENOENT', cause: { code: 'ENOSPC' }, expected: 'NotFound' },
        { name: 'uses the supplied errno for a numeric code', code: 'EEXIST', cause: { code: 42 }, expected: 'AlreadyExists' },
        { name: 'ignores an errno in the message', code: undefined, cause: new Error('ENOENT'), expected: 'Unknown' },
        { name: 'ignores inherited names on the code map', code: 'constructor', cause: undefined, expected: 'Unknown' },
    ])('$name', ({ code, cause, expected }) => {
        assert.strictEqual(systemError({ module: 'kernel', method: 'call', code })(cause).reason._tag, expected);
    });
});
