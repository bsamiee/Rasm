import { CodePointMapData8, CodePointSetData, GeneralCategoryGroup, GraphemeClusterBreak, JoiningType } from '@rasm/icu/icu4x';
import { median } from 'd3-array';
import { Array, Effect, Number, Option, Order, Record, Result, Struct } from 'effect';
import { TypesettingError } from '#/errors';
import type { FontInstance } from '#/font/instance';
import { KerningProfile } from '#/kerning/profile';
import { CursiveJoin } from '#/text/cursive-join';
import { ScriptRun } from '#/text/script-run';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const LONE_PUNCTUATION = /^\p{P}$/v;
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const JOINING = CodePointMapData8.createJoiningType();
const ZWJ = String.fromCodePoint(...CodePointMapData8.createGraphemeClusterBreak().iterRangesForValue(GraphemeClusterBreak.Zwj.toIntegerValue()));
const BY_FIT = Order.mapInput(Order.Tuple([Order.Number, Order.flip(Order.Number)]), ({ gap, rise }: { readonly gap: number; readonly rise: number }) => [gap - Math.abs(rise), Math.abs(rise)] as const);

// --- [TYPES] ---------------------------------------------------------------------------

type Pair = { readonly text: string; readonly preceding: { readonly span: Span; readonly font: FontInstance }; readonly following: { readonly span: Span }; readonly left: KerningProfile; readonly right: KerningProfile; readonly side: 'left' | 'right'; readonly metricsKerning: number; readonly scale: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const BEARINGS = { left: { facing: 'right', of: ({ left }: KerningProfile) => Number.ReducerMin.combineAll(left.values()) }, right: { facing: 'left', of: ({ right, advance }: KerningProfile) => advance - Number.ReducerMax.combineAll(right.values()) } } as const satisfies Record<
    Pair['side'],
    { readonly facing: Pair['side']; readonly of: (profile: KerningProfile) => number }
>;

const measure = (font: FontInstance, script: string) => {
    const { dual, right, left } = Record.map({ dual: JoiningType.DualJoining, right: JoiningType.RightJoining, left: JoiningType.LeftJoining }, (type) =>
        Array.fromIterable(JOINING.iterRangesForValue(type.toIntegerValue()))
            .filter((codePoint) => LETTERS.contains(codePoint))
            .map((codePoint) => String.fromCodePoint(codePoint))
            .filter((letter) => font.face.covers(letter) && ScriptRun.of(letter).some(({ code }) => code === script)),
    );
    const glyphs = (text: string) => new Set(font.shape(text).glyphs.map(Struct.get('glyph')));
    const bearings = (forms: readonly string[], side: Pair['side']) => forms.map((form) => BEARINGS[side].of(KerningProfile.of(font.shape(form)))).filter((bearing) => bearing >= 0 && globalThis.Number.isFinite(bearing));
    const floors = new Map<Pair['side'], Option.Option<number>>();
    const floor = (side: Pair['side']) =>
        floors.getOrInsertComputed(side, () => {
            const leading = bearings(
                right.flatMap((letter) => [letter, `${ZWJ}${letter}`]),
                side,
            );
            const trailing = bearings([...dual, ...right, ...left, ...[...dual, ...left].map((letter) => `${letter}${ZWJ}`)], BEARINGS[side].facing);
            return Option.fromUndefinedOr(median(Array.cartesianWith(leading, trailing, Number.sum)));
        });
    return { isJoined: dual.some((letter) => !glyphs(letter.repeat(3)).isSubsetOf(glyphs(letter))), floor };
};

const analyze = KerningProfile.analyze((font, script) => Effect.sync(() => measure(font, script)));

const kern = ({ rows, fallback, rise }: Parameters<typeof analyze>[0]['joins'], { text, preceding, following, left, right, side, metricsKerning, scale }: Pair, floor: (side: Pair['side']) => Option.Option<number>) => {
    const unit = following.span.slice(text);
    const lettersOf = (part: string) => CursiveJoin.of(part).flatMap(Struct.get('letters'));
    const facingLetters = { following: lettersOf(unit).slice(0, 2), preceding: lettersOf(preceding.span.slice(text)).slice(-1) };
    const { boundary, gap } = rows.find((row) => facingLetters[row.side].some(({ group }) => CursiveJoin.groups(row.groups).has(group))) ?? fallback;
    const { ascender, descender } = preceding.font.metrics.horizontal;
    const limit = { slant: boundary.slant * scale, top: Option.getOrElse(boundary.top, () => ascender) * scale, bottom: Option.getOrElse(boundary.bottom, () => descender) * scale };
    const [placedLeft, placedRight] = side === 'right' ? [left.bound('right', limit), right] : [left, right.bound('left', limit)];
    const reach = Math.round(rise * left.bandsPerEm);
    const fits = Array.filterMap(LONE_PUNCTUATION.test(unit) ? [] : Array.range(-reach, reach), (lift) => {
        const minimum = KerningProfile.minimumGap(placedLeft, placedRight, side === 'left' ? lift : -lift);
        return minimum === Infinity ? Result.failVoid : Result.succeed({ gap: minimum, rise: lift / left.bandsPerEm });
    });
    return Array.match(fits, {
        onEmpty: Option.none,
        onNonEmpty: (candidates) => {
            const fit = Array.max(candidates, BY_FIT);
            return gap.pipe(
                Option.orElse(() => floor(side)),
                Option.map((minimumGap) => ({ kerning: Math.min(minimumGap - fit.gap, metricsKerning), rise: fit.rise })),
            );
        },
    });
};

const JoinKerning = {
    units: (text: string, word: Span) =>
        Array.window([word.start, ...CursiveJoin.of(text, word).flatMap(({ span }) => [span.start, span.end]), word.end], 2)
            .map(([start, end]) => Span.between(start, end))
            .filter((span, index) => index % 2 === 1 || LONE_PUNCTUATION.test(span.slice(text))),
    separators: /^\p{Zs}?$/v,
    calibrate: (subject: Parameters<typeof analyze>[0]) => Effect.flatMap(analyze(subject), ({ isJoined, floor }) => (isJoined ? Effect.succeed({ fit: Option.none(), kern: (pair: Pair) => kern(subject.joins, pair, floor) }) : TypesettingError.of({ _tag: 'Unsupported' }, `cursive joins of ${subject.face.name()}`))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { JoinKerning };
