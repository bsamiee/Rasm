import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { systemError } from '@rasm/process/posix/errno';
import { Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(systemError, () => {
    it.each([
        { name: 'a code', code: 'ENOENT', cause: undefined, expected: 'NotFound' },
        { name: 'an alias of another code', code: 'EWOULDBLOCK', cause: undefined, expected: 'WouldBlock' },
        { name: 'a code without a tag', code: 'ENOSPC', cause: undefined, expected: 'Unknown' },
        { name: 'a code off its casing', code: 'enoent', cause: undefined, expected: 'Unknown' },
        { name: 'no code', code: undefined, cause: undefined, expected: 'Unknown' },
        { name: 'the name of an object member', code: 'constructor', cause: undefined, expected: 'Unknown' },
        { name: 'the code of its cause first', code: 'ENOENT', cause: Object.assign(new Error('denied'), { code: 'EPERM' }), expected: 'PermissionDenied' },
        { name: 'its own code when the cause holds one without a tag', code: 'ENOENT', cause: { code: 'ENOSPC' }, expected: 'NotFound' },
        { name: 'its own code when the cause holds a number', code: 'EEXIST', cause: { code: 42 }, expected: 'AlreadyExists' },
        { name: 'its own code when the cause is a primitive', code: 'EBUSY', cause: 'ENOENT', expected: 'Busy' },
        { name: 'a nonempty directory', code: 'ENOTEMPTY', cause: new Error('not empty'), expected: 'DirectoryNotEmpty' },
    ] as const)('classifies $name as $expected', ({ cause, code, expected }) => {
        const origin = { module: 'fs', method: 'rmdir', pathOrDescriptor: '/tmp/with spaces', description: 'remove failed' };
        const error = systemError({ ...origin, code, cause });
        assertTrue(error.reason._tag !== 'BadArgument');
        assert.deepStrictEqual(Struct.pick(error.reason, ['module', 'method', 'pathOrDescriptor', 'description', '_tag']), { ...origin, _tag: expected });
        assert.strictEqual(error.cause, cause);
    });
});
