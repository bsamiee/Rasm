import { assert, describe, it } from '@effect/vitest';
import { Element } from '@rasm/macos-automation/interface/element';
import { Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeSync(Element.Shortcut);
const encode = Schema.encodeSync(Element.Shortcut);
const read = Schema.decodeUnknownResult(Element.Shortcut);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Element.Shortcut', () => {
    it.each(['👩‍🎨', 'a\u0308', 'tab', 'f1', 'f19', 0, 65_535] as const)('reads %s as one key without modifiers', (key) => {
        assert.deepStrictEqual(decode({ key }), { key, modifiers: [] });
        assert.deepStrictEqual(encode({ key, modifiers: ['option', 'shift'] }), { key, modifiers: ['option', 'shift'] });
    });

    it.each(['', 'a\u0308b', '👩‍🎨👨‍🎨', 'f0', 'f20', -1, 65_536])('refuses %s as a key', (key) => {
        assert.include(read({ key }).pipe(Result.flip, Result.getOrThrow).message, 'key');
    });
});
