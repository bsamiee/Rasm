import { Schema } from 'effect';
import { omitDefault } from '#/omit-default';

// --- [VALUES] --------------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const UNMAPPED_CODE = 65_535;

// --- [TYPES] ---------------------------------------------------------------------------

const Character = Schema.String.check(Schema.makeFilter((text) => [...GRAPHEMES.segment(text)].length === 1, { expected: 'one character or a special key name' }));
const KeyCode = Schema.Natural.check(Schema.isLessThanOrEqualTo(UNMAPPED_CODE));

const KeyName = Schema.Literals([
    'return',
    'enter',
    'tab',
    'space',
    'delete',
    'forwardDelete',
    'escape',
    'clear',
    'home',
    'end',
    'pageUp',
    'pageDown',
    'left',
    'right',
    'down',
    'up',
    'help',
    'contextualMenu',
    'eisu',
    'kana',
    'globe',
    'fn',
    'capsLock',
    'volumeUp',
    'volumeDown',
    'mute',
    'missionControl',
    'spotlight',
    'dictation',
    'doNotDisturb',
]);

const Modifier = Schema.Literals(['command', 'shift', 'option', 'control', 'function']);

class Shortcut extends Schema.Opaque<Shortcut>()(Schema.Struct({ key: Schema.Union([KeyName, Schema.TemplateLiteral(['f', Schema.Literals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20])]), Character, KeyCode]), modifiers: omitDefault(Schema.Array(Modifier), []) })) {
    static readonly Character = Character;
    static readonly KeyCode = KeyCode;
    static readonly PhysicalKeyCode = Schema.Natural.check(Schema.isLessThan(UNMAPPED_CODE));
    static readonly KeyName = KeyName;
    static readonly Modifier = Modifier;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcut };
