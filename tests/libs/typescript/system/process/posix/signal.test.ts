import { constants } from 'node:os';
import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Signal } from '@rasm/process/posix/signal';
import { Option, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const signals = Struct.keys(constants.signals);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Signal', () => {
    it('knows every signal of the operating system', () => {
        assert.deepStrictEqual(signals.map(Signal.parse), signals.map(Option.some));
    });

    it.prop(
        'parses a signal with or without its prefix, in any casing, between blanks',
        { signal: Schema.Literals(signals), prefix: Schema.Literals(['', 'sig', 'SIG', 'Sig']), lead: Schema.Literals(['', ' ', '\t', '\n']), trail: Schema.Literals(['', ' ', '\r\n']), lower: Schema.Boolean },
        ({ signal, prefix, lead, trail, lower }) => {
            const stem = signal.slice('SIG'.length);
            assertSome(Signal.parse(`${lead}${prefix}${lower ? stem.toLowerCase() : stem}${trail}`), signal);
        },
    );

    it.each(['', ' \t\n ', 'SIG', 'SIGSIGTERM', '9', 'SIG TERM', 'SIGFAKE', '__proto__'])('refuses %j', (input) => {
        assert.deepStrictEqual(Signal.parse(input), Option.none());
    });
});
