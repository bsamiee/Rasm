import { CodePointMapData8, CodePointSetData, GeneralCategoryGroup, GraphemeClusterBreak, JoiningType } from '@rasm/icu/icu4x';
import { Array, Cache, Effect, Function, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { TypesettingError } from '#/errors';
import type { FontFace } from '#/font/face';
import type { FontInstance } from '#/font/instance';
import { KerningProfile } from '#/kerning/profile';
import type { CharacterStyle } from '#/style/character';
import { CursiveJoin } from '#/text/cursive-join';
import { ScriptRun } from '#/text/script-run';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const LONE_PUNCTUATION = /^\p{P}$/v;
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const ZWJ = String.fromCodePoint(...CodePointMapData8.createGraphemeClusterBreak().iterRangesForValue(GraphemeClusterBreak.Zwj.toIntegerValue()));
const BY_FIT = Order.mapInput(Order.Tuple([Order.Number, Order.flip(Order.Number)]), ({ gap, rise }: { readonly gap: number; readonly rise: number }) => [gap - Math.abs(rise), Math.abs(rise)] as const);
const BEARINGS = { left: { facing: 'right', of: ({ left }: KerningProfile) => Number.ReducerMin.combineAll(left.values()) }, right: { facing: 'left', of: ({ right, advance }: KerningProfile) => advance - Number.ReducerMax.combineAll(right.values()) } } as const satisfies Record<
    Pair['side'],
    { readonly facing: Pair['side']; readonly of: (profile: KerningProfile) => number }
>;

// --- [TYPES] ---------------------------------------------------------------------------

type Optical = Extract<CharacterStyle['kerning'], { readonly _tag: 'Optical' }>;
type Subject = Pick<FontInstance, 'character' | 'synthesis'> & { readonly script: string };
type Pair = { readonly text: string; readonly preceding: { readonly span: Span; readonly font: FontInstance }; readonly following: { readonly span: Span }; readonly left: KerningProfile; readonly right: KerningProfile; readonly side: 'left' | 'right'; readonly metricsKerning: number; readonly scale: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGroups = Function.memoize((groups: readonly string[]) => new Set(groups.flatMap((name) => Option.toArray(Schema.decodeOption(CursiveJoin.Group)(name))).map((group) => group.toIntegerValue())));
const measure = (font: FontInstance, script: string) => {
    const { dual, right, left } = Record.map({ dual: JoiningType.DualJoining, right: JoiningType.RightJoining, left: JoiningType.LeftJoining }, (type) =>
        Array.fromIterable(CodePointMapData8.createJoiningType().iterRangesForValue(type.toIntegerValue()))
            .filter((codePoint) => LETTERS.contains(codePoint))
            .map((codePoint) => String.fromCodePoint(codePoint))
            .filter((letter) => font.face.covers(letter) && ScriptRun.of(letter).some(({ code }) => code === script)),
    );
    const glyphs = (text: string) => new Set(font.shape(text).glyphs.map(Struct.get('glyph')));
    const bearings = (forms: readonly string[], side: Pair['side']) => forms.map((form) => BEARINGS[side].of(KerningProfile.of(font.shape(form)))).filter((bearing) => bearing >= 0 && globalThis.Number.isFinite(bearing));
    const floor = Function.memoize(({ side }: { readonly side: Pair['side'] }) => {
        const leading = bearings(
            right.flatMap((letter) => [letter, `${ZWJ}${letter}`]),
            side,
        );
        const facing = bearings([...dual, ...right, ...left, ...[...dual, ...left].map((letter) => `${letter}${ZWJ}`)], BEARINGS[side].facing);
        const gaps = Array.sort(Array.cartesianWith(leading, facing, Number.sum), Order.Number);
        return Option.zipWith(Array.get(gaps, Math.floor((gaps.length - 1) / 2)), Array.get(gaps, Math.ceil((gaps.length - 1) / 2)), (low, high) => (low + high) / 2);
    });
    return { joined: dual.some((letter) => !glyphs(letter.repeat(3)).isSubsetOf(glyphs(letter))), floors: { left: () => floor(FLOORS.left), right: () => floor(FLOORS.right) } };
};
const FLOORS = { left: { side: 'left' }, right: { side: 'right' } } as const;
const SPACINGS = Function.memoize((face: FontFace) => Effect.runSync(Cache.make({ capacity: Infinity, lookup: ({ character, synthesis, script }: Subject) => Effect.sync(() => measure(face.at(character, synthesis), script)) })));
const kern = ({ rows, fallback, rise }: Optical['joins'], { text, preceding, following, left, right, side, metricsKerning, scale }: Pair, floor: () => Option.Option<number>) => {
    const unit = following.span.slice(text);
    const lettersOf = (part: string) => CursiveJoin.of(part).flatMap(Struct.get('letters'));
    const named = { following: lettersOf(unit).slice(0, 2), preceding: lettersOf(preceding.span.slice(text)).slice(-1) };
    const { boundary, gap } = rows.find((row) => named[row.side].some(({ group }) => decodeGroups(row.groups).has(group.toIntegerValue()))) ?? fallback;
    const { ascender, descender } = preceding.font.metrics.horizontal;
    const limit = { slant: boundary.slant * scale, top: Option.getOrElse(boundary.top, () => ascender) * scale, bottom: Option.getOrElse(boundary.bottom, () => descender) * scale };
    const [placedLeft, placedRight] = side === 'right' ? [left.bound('right', limit), right] : [left, right.bound('left', limit)];
    const reach = Math.round(rise * left.bandsPerEm);
    const fits = Array.filterMap(Array.range(-reach, reach), (lift) => {
        const gaps = [...KerningProfile.measureGaps(placedLeft, placedRight, { following: side, rise: lift }).values()];
        return Array.isArrayNonEmpty(gaps) ? Result.succeed({ gap: Array.min(gaps, Order.Number), rise: lift / left.bandsPerEm }) : Result.failVoid;
    });
    return Array.match(LONE_PUNCTUATION.test(unit) ? [] : fits, {
        onEmpty: Option.none,
        onNonEmpty: (held) => {
            const fit = Array.max(held, BY_FIT);
            return gap.pipe(
                Option.orElse(floor),
                Option.map((kept) => ({ kerning: Math.min(kept - fit.gap, metricsKerning), rise: fit.rise })),
            );
        },
    });
};

const JoinKerning = {
    units: (text: string, word: Span) =>
        Array.window([word.start, ...CursiveJoin.of(text, word).flatMap(({ span }) => [span.start, span.end]), word.end], 2)
            .map(([start, end]) => Span.between(start, end))
            .filter((span, at) => at % 2 === 1 || LONE_PUNCTUATION.test(span.slice(text))),
    separators: /^\p{Zs}?$/v,
    calibrate: ({ face, joins, ...subject }: Subject & Optical & { readonly face: FontFace }) =>
        SPACINGS(face).pipe(
            Cache.get(Struct.pick(subject, ['character', 'synthesis', 'script'])),
            Effect.flatMap(({ joined, floors }) => (joined ? Effect.succeed({ fit: Option.none(), kern: (pair: Pair) => kern(joins, pair, floors[pair.side]) }) : TypesettingError.of({ _tag: 'Unsupported' }, `cursive joins of ${face.name()}`))),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { JoinKerning };
