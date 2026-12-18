import { assert, describe, it } from '@effect/vitest';
import { Element } from '@rasm/macos-automation/interface/element';
import { Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Element.Shortcut', () => {
    it.each(['👩‍🎨', 'a\u0308', 'tab', 'f1', 'f19', 0, 65_535] as const)('reads %s as one key without modifiers', (key) => {
        assert.deepStrictEqual(Schema.decodeSync(Element.Shortcut)({ key }), { key, modifiers: [] });
    });

    it.each(['', 'ab', 'f0', 'f20', -1, 65_536])('refuses %s as a key', (key) => {
        assert.include(Schema.decodeResult(Element.Shortcut)({ key }).pipe(Result.flip, Result.getOrThrow).message, 'key');
    });
});
