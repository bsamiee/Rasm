import { Option, Record, Schema, Struct } from 'effect';
import { Block, EastAsianWidth, GeneralCategory, GeneralCategoryGroup, Script, ScriptWithExtensions } from 'icu';

// --- [TYPES] ---------------------------------------------------------------------------

type Ink = { readonly advance: number; readonly left: number; readonly right: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const HAN = Script.Han.toIntegerValue();
const KANA = new Set([Block.Hiragana, Block.Katakana, Block.CjkStrokes, Block.KatakanaPhoneticExtensions]);
const WIDE = new Set([EastAsianWidth.Wide, EastAsianWidth.Fullwidth]);
const LETTERS = GeneralCategoryGroup.letter().union(GeneralCategoryGroup.mark());
const PUNCTUATION = GeneralCategoryGroup.punctuation();
const CLASSES = {
    'ideographic-space': ({ codePoint }) => codePoint === 0x30_00,
    'middle-dot': ({ codePoint }) => [0xb7, 0x20_27, 0x30_fb].includes(codePoint),
    colon: ({ codePoint }) => [0xff_1a, 0xff_1b].includes(codePoint),
    dot: ({ codePoint }) => [0x30_01, 0x30_02, 0xff_0c, 0xff_0e].includes(codePoint),
    opening: (point) => [0x20_18, 0x20_1c].includes(point.codePoint) || (point.category === GeneralCategory.OpenPunctuation && point.fullwidth),
    closing: (point) => [0x20_19, 0x20_1d].includes(point.codePoint) || (point.category === GeneralCategory.ClosePunctuation && point.fullwidth),
    'narrow-opening': ({ category }) => category === GeneralCategory.OpenPunctuation,
    'narrow-closing': ({ category }) => category === GeneralCategory.ClosePunctuation,
    ideograph: ({ codePoint, category, block }) => EXTENSIONS.hasScript(codePoint, HAN) || (KANA.has(block) && !PUNCTUATION.contains(category)),
    letter: ({ category, width }) => LETTERS.contains(category) && !WIDE.has(width),
    numeral: ({ category, width }) => category === GeneralCategory.DecimalNumber && width !== EastAsianWidth.Fullwidth,
} as const satisfies Record<string, (point: { readonly codePoint: number; readonly category: GeneralCategory; readonly width: EastAsianWidth; readonly block: Block; readonly fullwidth: boolean }) => boolean>;
const DRAWN = {
    closing: ({ advance, right }) => right <= advance / 2,
    opening: ({ advance, left }) => left >= advance / 2,
    'middle-dot': ({ advance, left, right }) => right - left <= advance / 2 && left >= advance / 4,
} as const satisfies Partial<Record<keyof typeof CLASSES, (ink: Ink) => boolean>>;
const INKED: Partial<Record<keyof typeof CLASSES | 'other', { readonly kept: readonly (keyof typeof DRAWN)[]; readonly otherwise: keyof typeof CLASSES | 'other' }>> = {
    opening: { kept: ['opening'], otherwise: 'narrow-opening' },
    closing: { kept: ['closing'], otherwise: 'narrow-closing' },
    colon: { kept: ['closing', 'middle-dot'], otherwise: 'other' },
    dot: { kept: ['closing', 'middle-dot'], otherwise: 'other' },
};

// --- [MODELS] --------------------------------------------------------------------------

const CharacterClass = Schema.Literals([...Struct.keys(CLASSES), 'other']).pipe((schema) =>
    Object.assign(schema, {
        of: (codePoint: number, ink?: Ink): typeof schema.Type => {
            const [width, block] = [EastAsianWidth.forChar(codePoint), Block.forChar(codePoint)];
            const point = { codePoint, category: GeneralCategory.forChar(codePoint), width, block, fullwidth: block === Block.CjkSymbolsAndPunctuation || width === EastAsianWidth.Fullwidth };
            const unicode = Record.keys(CLASSES).find((kind) => CLASSES[kind](point)) ?? 'other';
            return Option.match(Option.all([Option.fromUndefinedOr(INKED[unicode]), Option.fromUndefinedOr(ink)]), {
                onNone: () => unicode,
                onSome: ([{ kept, otherwise }, drawn]) => kept.find((kind) => DRAWN[kind](drawn)) ?? otherwise,
            });
        },
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterClass };
