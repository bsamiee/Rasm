import { readdir } from 'node:fs/promises';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { systemError } from '@rasm/process/system-error';
import { Effect, Struct } from 'effect';
import { Assert } from 'effect/testing';

// --- [TESTS] ---------------------------------------------------------------------------

describe(systemError, () => {
    it.effect.each([
        { name: 'a missing folder', fail: () => readdir('/missing'), expected: 'NotFound' },
        { name: 'a file read as a folder', fail: () => readdir(process.execPath), expected: 'BadResource' },
        { name: 'a missing module', fail: () => import(`${process.cwd()}/missing.json`), expected: 'NotFound' },
        { name: 'a process that ended', fail: () => Promise.try(() => process.kill(2 ** 30, 0)), expected: 'NotFound' },
        { name: 'an error without a code', fail: () => Promise.reject(new Error('ENOENT')), expected: 'Unknown' },
    ] as const)(
        'reads $expected from what Node throws for $name, and keeps it as the cause',
        Effect.fnUntraced(function* ({ fail, expected }) {
            const [thrown] = yield* Effect.promise(() => Promise.allSettled([fail()]));
            assertTrue(thrown.status === 'rejected');
            const cause: unknown = thrown.reason;
            const details = { module: 'FileSystem', method: 'read', pathOrDescriptor: '/with spaces', description: 'read failed' };
            const error = systemError(details)(cause);
            Assert.hasTag(error.reason, expected);
            assert.deepStrictEqual({ ...Struct.pick(error.reason, ['module', 'method', 'pathOrDescriptor', 'description', '_tag']), cause: error.cause }, { ...details, _tag: expected, cause });
        }),
    );

    it.each([
        { name: 'alone', code: 'EWOULDBLOCK', cause: undefined, expected: 'WouldBlock' },
        { name: 'behind the code of the cause', code: 'ENOENT', cause: { code: 'EPERM' }, expected: 'PermissionDenied' },
        { name: 'where the cause holds a code without a reason', code: 'ENOENT', cause: { code: 'ENOSPC' }, expected: 'NotFound' },
        { name: 'where the cause holds a number', code: 'EEXIST', cause: { code: 42 }, expected: 'AlreadyExists' },
        { name: 'only by its own name', code: 'constructor', cause: undefined, expected: 'Unknown' },
    ] as const)('reads a stated code $name', ({ code, cause, expected }) => {
        assert.strictEqual(systemError({ module: 'kernel', method: 'call', code })(cause).reason._tag, expected);
    });
});
