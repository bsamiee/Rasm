import type { Capitalization, OTFFigureStyle, Position, TextDefault } from 'adobe:indesign';
import { Array, type Record } from 'effect';
import type { MemberName } from '#/scripting/application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STYLISTIC_SETS = 20;
const STYLISTIC_TAGS = Array.makeBy(STYLISTIC_SETS, (index) => `ss${String(index + 1).padStart(2, '0')}`);
const FEATURE_FLAGS = {
    otfTitling: 'titl',
    otfContextualAlternate: 'calt',
    otfDiscretionaryLigature: 'dlig',
    otfStylisticAlternate: 'salt',
    otfJustificationAlternate: 'jalt',
    ligatures: 'liga',
    otfLocale: 'locl',
    otfFraction: 'frac',
    otfOrdinal: 'ordn',
    otfSwash: 'swsh',
    otfHistorical: 'hist',
    otfSlashedZero: 'zero',
} as const satisfies { readonly [K in keyof TextDefault as TextDefault[K] extends boolean ? K : never]?: string };
const FEATURE_MEMBERS: Readonly<Record<keyof Pick<TextDefault, 'capitalization' | 'otfFigureStyle' | 'position'>, Record.ReadonlyRecord<string, readonly string[]>>> = {
    capitalization: { CAP_TO_SMALL_CAP: ['c2sc', 'smcp'], SMALL_CAPS: ['smcp'], NORMAL: [], ALL_CAPS: [], LOWER_CASE: [] } satisfies Record<MemberName<typeof Capitalization>, readonly string[]>,
    otfFigureStyle: { TABULAR_LINING: ['tnum', 'lnum'], PROPORTIONAL_OLDSTYLE: ['pnum', 'onum'], PROPORTIONAL_LINING: ['pnum', 'lnum'], TABULAR_OLDSTYLE: ['tnum', 'onum'], DEFAULT_VALUE: [] } satisfies Record<MemberName<typeof OTFFigureStyle>, readonly string[]>,
    position: { OT_SUPERSCRIPT: ['sups'], OT_SUBSCRIPT: ['subs'], OT_NUMERATOR: ['numr'], OT_DENOMINATOR: ['dnom'], NORMAL: [], SUPERSCRIPT: [], SUBSCRIPT: [] } satisfies Record<MemberName<typeof Position>, readonly string[]>,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FEATURE_FLAGS, FEATURE_MEMBERS, STYLISTIC_SETS, STYLISTIC_TAGS };
