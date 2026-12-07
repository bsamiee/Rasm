import { assert, describe, it } from '@effect/vitest';
import { systemError } from '@rasm/process/errno';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(systemError, () => {
    it.each([
        { code: 'ENOENT', expected: 'NotFound' },
        { code: 'ESRCH', expected: 'NotFound' },
        { code: 'EACCES', expected: 'PermissionDenied' },
        { code: 'EPERM', expected: 'PermissionDenied' },
        { code: 'EEXIST', expected: 'AlreadyExists' },
        { code: 'EBADF', expected: 'BadResource' },
        { code: 'EISDIR', expected: 'BadResource' },
        { code: 'ENOTDIR', expected: 'BadResource' },
        { code: 'ELOOP', expected: 'BadResource' },
        { code: 'ENOTSOCK', expected: 'BadResource' },
        { code: 'EBUSY', expected: 'Busy' },
        { code: 'ETXTBSY', expected: 'Busy' },
        { code: 'ENOTEMPTY', expected: 'DirectoryNotEmpty' },
        { code: 'EBADMSG', expected: 'InvalidData' },
        { code: 'EILSEQ', expected: 'InvalidData' },
        { code: 'ETIMEDOUT', expected: 'TimedOut' },
        { code: 'EAGAIN', expected: 'WouldBlock' },
        { code: 'EWOULDBLOCK', expected: 'WouldBlock' },
        { code: 'enoent', expected: 'Unknown' },
        { code: 'ENOSPC', expected: 'Unknown' },
        { code: '', expected: 'Unknown' },
        { code: undefined, expected: 'Unknown' },
        { code: 'toString', expected: 'Unknown' },
        { code: 'constructor', expected: 'Unknown' },
        { code: '__proto__', expected: 'Unknown' },
    ])('classifies $code as $expected', ({ code, expected }) => {
        assert.strictEqual(systemError({ module: 'os', method: 'call', code }).reason._tag, expected);
    });
});
