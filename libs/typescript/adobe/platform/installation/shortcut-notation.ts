import { type Element, ElementShortcut } from '@rasm/macos-automation/interface/element';
import { Array, Filter, Option, Record, Schema, SchemaGetter } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const KEYS: Record.ReadonlyRecord<string, ElementShortcut['key']> = {
    'Up Arrow': 'up',
    'Down Arrow': 'down',
    'Left Arrow': 'left',
    'Right Arrow': 'right',
    'Page Up': 'pageUp',
    'Page Down': 'pageDown',
    Return_Mac: 'return',
    Enter_Mac: 'enter',
    Delete_Mac: 'delete',
    Del_Mac: 'forwardDelete',
    'Num 0': 0x52,
    'Num 1': 0x53,
    'Num 2': 0x54,
    'Num 3': 0x55,
    'Num 4': 0x56,
    'Num 5': 0x57,
    'Num 6': 0x58,
    'Num 7': 0x59,
    'Num 8': 0x5b,
    'Num 9': 0x5c,
    'Num +': 0x45,
    'Num -': 0x4e,
    'Num /': 0x4b,
};
const MODIFIERS: Record.ReadonlyRecord<string, typeof Element.Modifier.Type> = { Cmd: 'command', Shift: 'shift', Opt: 'option', Ctrl: 'control', Control: 'control' };
const SHORTCUT = new RegExp(`^(?<modifiers>(?:(?:${Record.keys(MODIFIERS).map(RegExp.escape).join('|')})\\+)*)(?:#Keyboard_)?(?<key>.+)$`, 'u');

// --- [TYPES] ---------------------------------------------------------------------------

const ShortcutNotation: Schema.Codec<ElementShortcut, string> = Schema.String.pipe(
    Schema.decodeTo(ElementShortcut, {
        decode: SchemaGetter.transform((text: string) => {
            const { modifiers = '', key = '' } = SHORTCUT.exec(text)?.groups ?? {};
            return {
                key: Option.getOrElse(Record.get(KEYS, key), () => key.toLowerCase()),
                modifiers: Array.filterMap(
                    modifiers.split('+'),
                    Filter.fromPredicateOption((name: string) => Record.get(MODIFIERS, name)),
                ),
            };
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutNotation };
