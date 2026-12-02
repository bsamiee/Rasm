import { Element } from '@rasm/macos-automation/element';
import { Array, Effect, Function, Option, Record, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODIFIERS: Record.ReadonlyRecord<string, typeof Element.Modifier.Type> = { Cmd: 'command', Shift: 'shift', Opt: 'option', Ctrl: 'control', Control: 'control' };
const KEYS: Record.ReadonlyRecord<string, (typeof Element.Shortcut.Type)['key']> = {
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
const SHORTCUT = new RegExp(`^(?<held>(?:(?:${Record.keys(MODIFIERS).map(RegExp.escape).join('|')})\\+)*)(?:#Keyboard_)?(?<key>.+)$`, 'u');

// --- [MODELS] --------------------------------------------------------------------------

const decodeKey = Schema.decodeOption(Element.Shortcut.fields.key);
const ShortcutNotation = Schema.String.pipe(
    Schema.decodeTo(Element.Shortcut, {
        decode: SchemaGetter.transformEffect((text: string) => {
            const { held = '', key = '' } = SHORTCUT.exec(text)?.groups ?? {};
            const resolved = Option.orElse(decodeKey(key.toLowerCase()), () => Record.get(KEYS, key));
            const modifiers = Array.filterMap(held.split('+'), (name) => Result.fromOption(Record.get(MODIFIERS, name), Function.constVoid));
            return Effect.fromOption(Option.map(resolved, (step) => ({ key: step, modifiers }))).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'a key the shortcut set names' }, text)));
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutNotation };
