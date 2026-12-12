import { assert, it } from '@effect/vitest';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('decodes a modifier beside a letter holding the keyboard prefix', () => {
    assert.deepStrictEqual(Schema.decodeSync(ShortcutNotation)('Ctrl+#Keyboard_A'), { key: 'a', modifiers: ['control'] });
});

it.each([
    ['Num +', 0x45],
    ['+', '+'],
    ['F12', 'f12'],
] as const)('distinguishes %s from other keys', (notation, key) => {
    assert.strictEqual(Schema.decodeSync(ShortcutNotation)(notation).key, key);
});

it('retains both modifiers on a literal plus key', () => {
    assert.deepStrictEqual(Schema.decodeSync(ShortcutNotation)('Cmd+Opt++'), { key: '+', modifiers: ['command', 'option'] });
});

it.each(['', 'Shift+', 'F20'])('rejects invalid shortcut %j', (notation) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(ShortcutNotation)(notation)));
});
