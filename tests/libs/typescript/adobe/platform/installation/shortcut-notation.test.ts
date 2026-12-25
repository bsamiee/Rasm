import { assert, describe, it } from '@effect/vitest';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { Option, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('ShortcutNotation', () => {
    it.each([
        { notation: 'Ctrl+#Keyboard_A', key: 'a', modifiers: ['control'] },
        { notation: 'Cmd+Opt++', key: '+', modifiers: ['command', 'option'] },
        { notation: '+', key: '+', modifiers: [] },
        { notation: 'Num +', key: 0x45, modifiers: [] },
        { notation: 'Cmd+#Keyboard_Num *', key: 0x43, modifiers: ['command'] },
        { notation: 'Cmd+#Keyboard_Num .', key: 0x41, modifiers: ['command'] },
        { notation: 'F12', key: 'f12', modifiers: [] },
    ] as const)('reads $notation as $key held with $modifiers', ({ notation, key, modifiers }) => {
        assert.deepStrictEqual(Schema.decodeSync(ShortcutNotation)(notation), { key, modifiers });
    });

    it.each(['', 'Shift+', 'F21'])('refuses %j', (notation) => {
        assert.deepStrictEqual(Schema.decodeOption(ShortcutNotation)(notation), Option.none());
    });
});
