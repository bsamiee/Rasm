import { assert, describe, it } from '@effect/vitest';
import { ExitError } from '@rasm/process/errors';
import { systemError } from '@rasm/process/posix/errno';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ExitError, () => {
    it.each<{
        readonly name: string;
        readonly input: Pick<ExitError, 'subject' | 'reason' | 'stdout' | 'stderr'>;
        readonly expected: string;
    }>([
        {
            name: 'exited with stderr ignores stdout',
            input: { subject: 'git status', reason: { _tag: 'Exited', code: 128 }, stdout: 'out line', stderr: '  fatal: not a repo \n' },
            expected: 'git status exited 128: fatal: not a repo',
        },
        {
            name: 'exited with blank stderr falls back to trimmed stdout',
            input: { subject: 'tool run', reason: { _tag: 'Exited', code: 2 }, stdout: '  usage error \n', stderr: '  \t\n ' },
            expected: 'tool run exited 2: usage error',
        },
        {
            name: 'exited with whitespace-only streams omits separator',
            input: { subject: 'false', reason: { _tag: 'Exited', code: 1 }, stdout: ' \t\n ', stderr: ' \n ' },
            expected: 'false exited 1',
        },
        {
            name: 'signaled with stderr names signal and stderr',
            input: { subject: 'worker', reason: { _tag: 'Signaled', signal: 'SIGKILL' }, stdout: 'partial', stderr: ' out of memory ' },
            expected: 'worker signaled SIGKILL: out of memory',
        },
    ])('formats message and preserves raw streams for $name', ({ input, expected }) => {
        const error = ExitError.of(input);
        assert.deepStrictEqual({ _tag: error._tag, subject: error.subject, reason: error.reason, stdout: error.stdout, stderr: error.stderr, message: error.message }, { _tag: 'ExitError' as const, ...input, message: expected });
    });
});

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
