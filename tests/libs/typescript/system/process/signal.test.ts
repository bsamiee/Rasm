import { constants } from 'node:os';
import { assert, it } from '@effect/vitest';
import { Signal } from '@rasm/process/signal';
import { Array, Schema, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it('accepts local and remote signal names with or without SIG and sends the short name', () => {
    const signals = Array.dedupe([...Struct.keys(constants.signals), 'SIGBREAK', 'SIGINFO', 'SIGSTKFLT'] as const);
    const words = signals.map((signal) => signal.slice(3));
    const decode = Schema.decodeSync(Signal);
    const encode = Schema.encodeSync(Signal);

    assert.deepStrictEqual(
        signals.map((name) => decode(` \t${name.toLowerCase()}\r\n`)),
        signals,
    );
    assert.deepStrictEqual(
        words.map((name) => decode(name)),
        signals,
    );
    assert.deepStrictEqual(
        signals.map((signal) => encode(signal)),
        words,
    );
});

it('rejects incomplete, numeric and qualified names', () => {
    const decode = Schema.decodeOption(Signal);
    assert.deepStrictEqual(Array.getSomes(['', 'SIG', 'SIGSIGTERM', '9', 'SIG TERM', 'SIGTERM@vendor', '__proto__'].map((name) => decode(name))), []);
});
