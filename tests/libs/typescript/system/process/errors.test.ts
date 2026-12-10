import { assert, describe, it } from '@effect/vitest';
import { ExitError } from '@rasm/process/errors';
import { systemError } from '@rasm/process/posix/errno';
import { Effect, ErrorReporter } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ExitError, () => {
    it.effect(
        'round-trips exited and signaled errors through its schema codec',
        Effect.fnUntraced(function* () {
            yield* new TestSchema.Asserts(ExitError).verifyRoundTripEffect({ runs: 50, seed: 2026 });
        }),
    );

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
        {
            name: 'signaled with blank stderr falls back to trimmed stdout',
            input: { subject: 'worker', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: '  last line \n', stderr: '  ' },
            expected: 'worker signaled SIGTERM: last line',
        },
        {
            name: 'signaled with empty output names signal only',
            input: { subject: 'sleep 9', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: '', stderr: '' },
            expected: 'sleep 9 signaled SIGTERM',
        },
    ])('formats message and preserves raw streams for $name', ({ input, expected }) => {
        const error = ExitError.of(input);
        assert.deepStrictEqual({ _tag: error._tag, subject: error.subject, reason: error.reason, stdout: error.stdout, stderr: error.stderr, message: error.message }, { _tag: 'ExitError' as const, ...input, message: expected });
    });

    it.each([
        {
            reason: { _tag: 'Exited', code: 7 } as const,
            attributes: { 'process.command_line': 'worker --job', 'process.exit.code': 7 },
        },
        {
            reason: { _tag: 'Signaled', signal: 'SIGTERM' } as const,
            attributes: { 'process.command_line': 'worker --job', 'error.type': 'SIGTERM' as const },
        },
    ])('reports $reason._tag with severity, visibility and process attributes', ({ reason, attributes }) => {
        const error = ExitError.of({ subject: 'worker --job', reason, stdout: 'partial', stderr: 'diagnostic' });
        assert.strictEqual(error[ErrorReporter.severity], 'Warn');
        assert.strictEqual(error[ErrorReporter.ignore], false);
        assert.deepStrictEqual(error[ErrorReporter.attributes], attributes);
    });
});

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
        { code: 'ENAMETOOLONG', expected: 'BadResource' },
        { code: 'ENOTSOCK', expected: 'BadResource' },
        { code: 'EBUSY', expected: 'Busy' },
        { code: 'ETXTBSY', expected: 'Busy' },
        { code: 'ENOTEMPTY', expected: 'DirectoryNotEmpty' },
        { code: 'EBADMSG', expected: 'InvalidData' },
        { code: 'EILSEQ', expected: 'InvalidData' },
        { code: 'ETIMEDOUT', expected: 'TimedOut' },
        { code: 'EAGAIN', expected: 'WouldBlock' },
        { code: 'EWOULDBLOCK', expected: 'WouldBlock' },
        { code: 'ENOSPC', expected: 'Unknown' },
        { code: '__proto__', expected: 'Unknown' },
    ])('classifies errno $code as $expected', ({ code, expected }) => {
        assert.strictEqual(systemError({ module: 'os', method: 'call', code }).reason._tag, expected);
    });

    it.each([
        { name: 'recognized cause takes precedence over recognized option', cause: { code: 'EACCES' }, code: 'ENOENT', expected: 'PermissionDenied' },
        { name: 'recognized cause takes precedence over unknown option', cause: { code: 'EACCES' }, code: 'ENOSPC', expected: 'PermissionDenied' },
        { name: 'unknown cause falls back to recognized option', cause: { code: 'ENOSPC' }, code: 'ENOENT', expected: 'NotFound' },
        { name: 'nonstring cause code falls back to recognized option', cause: { code: 42 }, code: 'EEXIST', expected: 'AlreadyExists' },
        { name: 'missing cause code falls back to recognized option', cause: {}, code: 'EBUSY', expected: 'Busy' },
        { name: 'cause alone classifies', cause: { code: 'ETIMEDOUT' }, code: undefined, expected: 'TimedOut' },
        { name: 'neither code recognized', cause: { code: 'ECONNREFUSED' }, code: 'ENOSPC', expected: 'Unknown' },
        { name: 'neither code supplied', cause: undefined, code: undefined, expected: 'Unknown' },
    ])('$name', ({ cause, code, expected }) => {
        assert.strictEqual(systemError({ module: 'os', method: 'call', cause, code }).reason._tag, expected);
    });
});
