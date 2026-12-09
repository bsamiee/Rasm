import { assert, describe, it } from '@effect/vitest';
import { Signal } from '@rasm/process/posix/signal';
import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('POSIX signal', () => {
    it.each([
        { input: 'SIGTERM', expected: Option.some('SIGTERM') },
        { input: 'TERM', expected: Option.some('SIGTERM') },
        { input: 'SigKill', expected: Option.some('SIGKILL') },
        { input: '  sigint ', expected: Option.some('SIGINT') },
        { input: ' hup ', expected: Option.some('SIGHUP') },
        { input: 'usr2', expected: Option.some('SIGUSR2') },
        { input: '', expected: Option.none() },
        { input: '   ', expected: Option.none() },
        { input: 'SIG', expected: Option.none() },
        { input: 'SIGSIGTERM', expected: Option.none() },
        { input: 'SIGFAKE', expected: Option.none() },
        { input: '9', expected: Option.none() },
        { input: '__proto__', expected: Option.none() },
        { input: 'SIGTERM@openssh.com', expected: Option.none() },
    ])('parses $input into $expected', ({ input, expected }) => {
        assert.deepStrictEqual(Signal.parse(input), expected);
    });

    it.prop(
        'normalizes any canonical signal stripped of its SIG prefix and lowercased',
        [Signal],
        ([signal]) => {
            const bare = signal.slice(3).toLowerCase();
            assert.deepStrictEqual(Signal.parse(` ${bare}\t`), Option.some(signal));
        },
        { arbitrary: { seed: 2026 } },
    );
});
