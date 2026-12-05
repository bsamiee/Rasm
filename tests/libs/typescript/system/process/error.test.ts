import { assert, describe, it } from '@effect/vitest';
import { ExitError } from '@rasm/process/error';
import { Effect } from 'effect';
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
        readonly input: Pick<ExitError, 'command' | 'reason' | 'stdout' | 'stderr'>;
        readonly expected: string;
    }>([
        {
            name: 'exited with stderr ignores stdout',
            input: { command: 'git status', reason: { _tag: 'Exited', code: 128 }, stdout: 'out line', stderr: '  fatal: not a repo \n' },
            expected: 'git status exited 128: fatal: not a repo',
        },
        {
            name: 'exited with blank stderr falls back to trimmed stdout',
            input: { command: 'tool run', reason: { _tag: 'Exited', code: 2 }, stdout: '  usage error \n', stderr: '  \t\n ' },
            expected: 'tool run exited 2: usage error',
        },
        {
            name: 'exited with whitespace-only streams omits separator',
            input: { command: 'false', reason: { _tag: 'Exited', code: 1 }, stdout: ' \t\n ', stderr: ' \n ' },
            expected: 'false exited 1',
        },
        {
            name: 'signaled with stderr names signal and stderr',
            input: { command: 'worker', reason: { _tag: 'Signaled', signal: 'SIGKILL' }, stdout: 'partial', stderr: ' out of memory ' },
            expected: 'worker killed by SIGKILL: out of memory',
        },
        {
            name: 'signaled with blank stderr falls back to trimmed stdout',
            input: { command: 'worker', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: '  last line \n', stderr: '  ' },
            expected: 'worker killed by SIGTERM: last line',
        },
        {
            name: 'signaled with empty output names signal only',
            input: { command: 'sleep 9', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: '', stderr: '' },
            expected: 'sleep 9 killed by SIGTERM',
        },
    ])('formats message and preserves raw streams for $name', ({ input, expected }) => {
        const error = ExitError.of(input);
        assert.isTrue(Error.isError(error));
        assert.deepStrictEqual({ _tag: error._tag, command: error.command, reason: error.reason, stdout: error.stdout, stderr: error.stderr, message: error.message }, { _tag: 'ExitError' as const, ...input, message: expected });
    });

    it.effect(
        'routes Exited and Signaled independently through Effect.catchReason',
        Effect.fnUntraced(function* () {
            const exited = ExitError.of({ command: 'cmd', reason: { _tag: 'Exited', code: 7 }, stdout: 'o', stderr: 'e' });
            const signaled = ExitError.of({ command: 'cmd', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: 'o', stderr: 'e' });
            const caughtExited = yield* exited.pipe(Effect.catchReason('ExitError', 'Exited', (reason, error) => Effect.succeed([reason.code, error.stderr] as const)));
            const uncaughtSignaled = yield* Effect.flip(signaled.pipe(Effect.catchReason('ExitError', 'Exited', () => Effect.succeed('wrong'))));
            const caughtSignaled = yield* signaled.pipe(Effect.catchReason('ExitError', 'Signaled', (reason) => Effect.succeed(reason.signal)));
            assert.deepStrictEqual([caughtExited, uncaughtSignaled.reason, caughtSignaled], [[7, 'e'], { _tag: 'Signaled', signal: 'SIGTERM' }, 'SIGTERM']);
        }),
    );
});
