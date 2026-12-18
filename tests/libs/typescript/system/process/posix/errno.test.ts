import { assert, describe, it } from '@effect/vitest';
import { systemError } from '@rasm/process/posix/errno';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(systemError, () => {
    it.each([
        { code: 'ENOENT', expected: 'NotFound' },
        { code: '__proto__', expected: 'Unknown' },
    ])('classifies errno $code as $expected', ({ code, expected }) => {
        assert.strictEqual(systemError({ module: 'os', method: 'call', code }).reason._tag, expected);
    });

    it.each([
        { name: 'recognized cause takes precedence over recognized option', cause: { code: 'EACCES' }, code: 'ENOENT', expected: 'PermissionDenied' },
        { name: 'unknown cause falls back to recognized option', cause: { code: 'ENOSPC' }, code: 'ENOENT', expected: 'NotFound' },
        { name: 'nonstring cause code falls back to recognized option', cause: { code: 42 }, code: 'EEXIST', expected: 'AlreadyExists' },
        { name: 'neither code recognized', cause: { code: 'ECONNREFUSED' }, code: 'ENOSPC', expected: 'Unknown' },
    ])('$name', ({ cause, code, expected }) => {
        assert.strictEqual(systemError({ module: 'os', method: 'call', cause, code }).reason._tag, expected);
    });
});
