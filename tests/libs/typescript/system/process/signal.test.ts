import { constants } from 'node:os';
import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Signal } from '@rasm/process/signal';
import { Option, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeOption(Signal);
const encode = Schema.encodeSync(Signal);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Signal', () => {
    it.prop(
        'reads a signal of this system with or without its prefix, in any casing, between blanks, and writes the name kill takes',
        { signal: Schema.Literals(Struct.keys(constants.signals)), prefix: Schema.Literals(['', 'sig', 'SIG', 'Sig']), lead: Schema.Literals(['', ' ', '\t', '\n']), trail: Schema.Literals(['', ' ', '\r\n']), lower: Schema.Boolean },
        ({ signal, prefix, lead, trail, lower }) => {
            const [, name = ''] = signal.split('SIG');
            assertSome(decode(`${lead}${prefix}${lower ? name.toLowerCase() : name}${trail}`), signal);
            assert.strictEqual(encode(signal), name);
        },
    );

    it.each(['', ' \t\n ', 'SIG', 'SIGSIGTERM', '9', 'SIG TERM', 'SIGFAKE', '__proto__'])('refuses %j', (input) => {
        assert.deepStrictEqual(decode(input), Option.none());
    });
});
