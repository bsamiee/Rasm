import { assert, describe, it } from '@effect/vitest';
import { Signal } from '@rasm/process/posix/signal';
import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('POSIX signal', () => {
    it.each([
        { input: 'SIGTERM', expected: Option.some('SIGTERM') },
        { input: 'SigKill', expected: Option.some('SIGKILL') },
        { input: '', expected: Option.none() },
        { input: 'SIGSIGTERM', expected: Option.none() },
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
