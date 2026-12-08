import { Option, Record, Schema, Struct } from 'effect';
import { Block, EastAsianWidth, GeneralCategory, GeneralCategoryGroup, Script, ScriptWithExtensions } from 'icu';

// --- [TYPES] ---------------------------------------------------------------------------

type Ink = { readonly advance: number; readonly left: number; readonly right: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const EAST_ASIAN = [Script.Bopomofo, Script.Han, Script.Hangul, Script.Hiragana, Script.Katakana, Script.KhitanSmallScript, Script.Nushu, Script.Tangut, Script.Yi];
const FIXED = new Set([EastAsianWidth.Fullwidth, EastAsianWidth.Halfwidth, EastAsianWidth.Wide]);
const LETTERS = GeneralCategoryGroup.letter().union(GeneralCategoryGroup.mark());
const SYMBOLS = GeneralCategoryGroup.punctuation().union(GeneralCategory.OtherNumber.toGroup()).union(GeneralCategoryGroup.symbol().intersection(GeneralCategory.ModifierSymbol.toGroup().complement()));
const CLASSES = {
    'ideographic-space': ({ codePoint }) => codePoint === 0x30_00,
    'middle-dot': ({ codePoint }) => [0xb7, 0x20_27, 0x30_fb].includes(codePoint),
    colon: ({ codePoint }) => [0xff_1a, 0xff_1b].includes(codePoint),
    dot: ({ codePoint }) => [0x30_01, 0x30_02, 0xff_0c, 0xff_0e].includes(codePoint),
    opening: (point) => [0x20_18, 0x20_1c].includes(point.codePoint) || (point.category === GeneralCategory.OpenPunctuation && point.fullwidth),
    closing: (point) => [0x20_19, 0x20_1d].includes(point.codePoint) || (point.category === GeneralCategory.ClosePunctuation && point.fullwidth),
    'narrow-opening': ({ category }) => category === GeneralCategory.OpenPunctuation,
    'narrow-closing': ({ category }) => category === GeneralCategory.ClosePunctuation,
    ideograph: ({ codePoint, category, width, script }) =>
        codePoint === 0x30_13 || (width !== EastAsianWidth.Halfwidth && !SYMBOLS.contains(category) && (EAST_ASIAN.includes(script) || (width !== EastAsianWidth.Neutral && width !== EastAsianWidth.Narrow && EAST_ASIAN.some((each) => EXTENSIONS.hasScript(codePoint, each.toIntegerValue()))))),
    letter: ({ codePoint, category, width, language }) =>
        !FIXED.has(width) &&
        (LETTERS.contains(category) ||
            (category === GeneralCategory.OtherPunctuation &&
                ![0x22, 0x27, 0x2a, 0x2f, 0xb7, 0x20_20, 0x20_21, 0x20_26].includes(codePoint) &&
                language.pipe(
                    Option.flatMapNullishOr((tag) => new Intl.Locale(tag).maximize().script),
                    Option.flatMapNullishOr(Script.tryFromStr),
                    Option.exists((script) => script === Script.SimplifiedHan || script === Script.TraditionalHan),
                ))),
    numeral: ({ category, width }) => category === GeneralCategory.DecimalNumber && !FIXED.has(width),
} as const satisfies Record<string, (point: { readonly codePoint: number; readonly category: GeneralCategory; readonly width: EastAsianWidth; readonly script: Script; readonly fullwidth: boolean; readonly language: Option.Option<string> }) => boolean>;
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
        of: (cluster: string, { ink = Option.none(), language = Option.none() }: { readonly ink?: Option.Option<Ink>; readonly language?: Option.Option<string> } = {}): typeof schema.Type => {
            const codePoint = cluster.codePointAt(0) ?? 0;
            const width = EastAsianWidth.forChar(codePoint);
            const point = { codePoint, category: GeneralCategory.forChar(codePoint), width, script: Script.forChar(codePoint), fullwidth: width === EastAsianWidth.Fullwidth || Block.forChar(codePoint) === Block.CjkSymbolsAndPunctuation, language };
            const unicode = Iterator.from(cluster).some((character) => GeneralCategory.forChar(character.codePointAt(0) ?? 0) === GeneralCategory.EnclosingMark) ? 'other' : (Record.keys(CLASSES).find((kind) => CLASSES[kind](point)) ?? 'other');
            return Option.match(Option.all([Option.fromUndefinedOr(INKED[unicode]), ink]), {
                onNone: () => unicode,
                onSome: ([{ kept, otherwise }, drawn]) => kept.find((kind) => DRAWN[kind](drawn)) ?? otherwise,
            });
        },
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterClass };
