import { assert, it } from '@effect/vitest';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    ['Cmd', 'command'],
    ['Shift', 'shift'],
    ['Opt', 'option'],
    ['Ctrl', 'control'],
    ['Control', 'control'],
] as const)('decodes %s as %s without changing the letter', (notation, modifier) => {
    assert.deepStrictEqual(Schema.decodeSync(ShortcutNotation)(`${notation}+#Keyboard_A`), { key: 'a', modifiers: [modifier] });
});

it.each([
    ['Up Arrow', 'up'],
    ['Down Arrow', 'down'],
    ['Left Arrow', 'left'],
    ['Right Arrow', 'right'],
    ['Page Up', 'pageUp'],
    ['Page Down', 'pageDown'],
    ['Return_Mac', 'return'],
    ['Enter_Mac', 'enter'],
    ['Delete_Mac', 'delete'],
    ['Del_Mac', 'forwardDelete'],
    ['Num 0', 0x52],
    ['Num 1', 0x53],
    ['Num 2', 0x54],
    ['Num 3', 0x55],
    ['Num 4', 0x56],
    ['Num 5', 0x57],
    ['Num 6', 0x58],
    ['Num 7', 0x59],
    ['Num 8', 0x5b],
    ['Num 9', 0x5c],
    ['Num +', 0x45],
    ['Num -', 0x4e],
    ['Num /', 0x4b],
    ['/', '/'],
    ['+', '+'],
    ['F12', 'f12'],
    ['Z', 'z'],
] as const)('distinguishes %s from other keys', (notation, key) => {
    assert.strictEqual(Schema.decodeSync(ShortcutNotation)(notation).key, key);
});

it('retains both modifiers on a literal plus key', () => {
    assert.deepStrictEqual(Schema.decodeSync(ShortcutNotation)('Cmd+Opt++'), { key: '+', modifiers: ['command', 'option'] });
});

it.each(['', 'Shift+', 'Unknown+A', 'Num 10', 'F20'])('rejects invalid shortcut %j', (notation) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(ShortcutNotation)(notation)));
});

it('does not promise a reversible Adobe spelling for the many-to-one Ctrl notation', () => {
    const shortcut = Schema.decodeSync(ShortcutNotation)('Ctrl+A');
    assert.isTrue(Result.isFailure(Schema.encodeResult(ShortcutNotation)(shortcut)));
});
