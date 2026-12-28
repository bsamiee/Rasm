import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Signal } from '@rasm/process/signal';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const decode = Schema.decodeOption(Signal);
const encode = Schema.encodeSync(Signal);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Signal', () => {
    it.each([
        { input: ' \tsIgTeRm\r\n', signal: 'SIGTERM', word: 'TERM' },
        { input: 'usr2', signal: 'SIGUSR2', word: 'USR2' },
        { input: 'SIGINFO', signal: 'SIGINFO', word: 'INFO' },
        { input: 'stkflt', signal: 'SIGSTKFLT', word: 'STKFLT' },
    ] as const)('normalizes $signal and encodes it as $word', ({ input, signal, word }) => {
        assertSome(decode(input), signal);
        assert.strictEqual(encode(signal), word);
    });

    it.each(['', 'SIG', 'SIGSIGTERM', '9', 'SIG TERM', 'SIGTERM@vendor', '__proto__'])('refuses %j', (input) => {
        assertNone(decode(input));
    });
});
