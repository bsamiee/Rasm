import { Array, Effect, MutableHashMap, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { JoiningType } from 'icu';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { Variations } from '#/font/variations';
import type { OpticalKerning } from '#/kerning/optical';
import { Profile } from '#/kerning/profile';
import { ShapedText } from '#/shaping/shaped-text';
import type { CharacterStyle } from '#/style/character';
import { Joining } from '#/text/joining';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Subject = { readonly synthesis: typeof Face.Synthesis.Type; readonly style: CharacterStyle; readonly script: ScriptRun['code'] };
type Pair = {
    readonly text: string;
    readonly preceding: { readonly span: Span; readonly face: Pick<Face, 'metrics'> };
    readonly following: { readonly span: Span };
    readonly left: Profile;
    readonly right: Profile;
    readonly side: 'left' | 'right';
    readonly stated: number;
    readonly scale: number;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const LONE_PUNCTUATION = /^\p{P}$/u;
const ZWJ = '\u{200D}';
const BY_FIT = Order.mapInput(Order.Tuple([Order.Number, Order.flip(Order.Number)]), ({ gap, rise }: { readonly gap: number; readonly rise: number }) => [gap - Math.abs(rise), Math.abs(rise)] as const);
const BEARINGS = {
    left: { facing: 'right', of: ({ left }: Profile) => Number.ReducerMin.combineAll(left.values()) },
    right: { facing: 'left', of: ({ right, advance }: Profile) => advance - Number.ReducerMax.combineAll(right.values()) },
} as const satisfies Record<Pair['side'], { readonly facing: Pair['side']; readonly of: (profile: Profile) => number }>;

// --- [MODELS] --------------------------------------------------------------------------

const Boundary = Schema.Struct({
    slant: Schema.Finite.annotate({ description: 'Em from foot to top, positive toward preceding join' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    top: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face ascender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    foot: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face descender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
})
    .annotate({ description: 'Line in preceding join em, moved to touch its outline from the gap side' })
    .check(Schema.makeFilter(({ top, foot }) => Option.match(Option.all([top, foot]), { onNone: () => true, onSome: ([upper, lower]) => lower < upper }), { expected: 'foot < top' }));
const Rule = Schema.Struct({
    side: Schema.Literals(['following', 'preceding']).annotate({ description: 'Join whose letters groups match: first two of following join, or last of preceding join' }),
    groups: Schema.Array(Joining.Group),
    boundary: Boundary.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(Boundary.make({})))),
    gap: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Em join keeps from its boundary, negative overlapping it; median gap face sidebearings leave between joins when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
class JoinKerning extends Schema.Class<JoinKerning, { readonly brand: unique symbol }>('JoinKerning')(
    Schema.Struct({
        rows: Schema.Array(Rule).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        fallback: Rule.mapFields(Struct.omit(['side', 'groups'])).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({ boundary: Boundary.make({}), gap: Option.none() }))),
        rise: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))
            .annotate({ description: 'Most em following join shifts up or down to nest closer, 0 keeps one baseline' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    }).annotate({ description: 'Gap between cursive joins closes to boundary gap of first matching row or fallback, never looser than face kerning; ZWNJ boundaries keep theirs' }),
) {
    static readonly kerning = {
        units: (text: string, word: Span) =>
            Array.window([word.start, ...Joining.joins(text, word).flatMap((join) => [join.start, join.end]), word.end], 2)
                .map(([start, end]) => Span.make({ start, end }))
                .filter((span, at) => at % 2 === 1 || LONE_PUNCTUATION.test(span.slice(text))),
        separators: /^\p{Zs}?$/u,
        calibrate: ({ face, settings: { joins }, ...subject }: Subject & { readonly face: Face; readonly settings: Pick<OpticalKerning, 'joins'> }) => {
            const spacings = SPACINGS.getOrInsertComputed(face, MutableHashMap.empty);
            const { joined, floor } = spacings.pipe(
                MutableHashMap.get(subject),
                Option.getOrElse(() => {
                    const made = spacing(face, subject);
                    MutableHashMap.set(spacings, subject, made);
                    return made;
                }),
            );
            return joined ? Effect.succeed({ fit: Option.none(), kern: (pair: Pair) => joins.#kern(pair, floor(pair.side)) }) : TypographyError.unsupported(`cursive joins of ${face.name()}`)();
        },
    } as const;

    #kern({ text, preceding, following, left, right, side, stated, scale }: Pair, floor: Option.Option<number>) {
        return Option.liftPredicate(following.span.slice(text), (unit) => !LONE_PUNCTUATION.test(unit)).pipe(
            Option.flatMap((unit) => {
                const named = { following: Array.take(Joining.groups(unit), 2).map(Struct.get('group')), preceding: Array.takeRight(Joining.groups(preceding.span.slice(text)), 1).map(Struct.get('group')) };
                const { boundary, gap } = Array.findFirst(this.rows, (row) => row.groups.some((group) => named[row.side].includes(group))).pipe(Option.getOrElse(() => this.fallback));
                const { ascender, descender } = preceding.face.metrics.extents.horizontal;
                const limit = { slant: boundary.slant * scale, top: Option.getOrElse(boundary.top, () => ascender) * scale, foot: Option.getOrElse(boundary.foot, () => descender) * scale };
                const [placedLeft, placedRight] = side === 'right' ? [left.bound('right', limit), right] : [left, right.bound('left', limit)];
                const reach = Math.round(this.rise * left.bandsPerEm);
                const fits = Array.filterMap(Array.range(-reach, reach), (lift) => {
                    const gaps = [...Profile.measureGaps(placedLeft, placedRight, { following: side, rise: lift }).values()];
                    return Array.isArrayNonEmpty(gaps) ? Result.succeed({ gap: Array.min(gaps, Order.Number), rise: lift / left.bandsPerEm }) : Result.failVoid;
                });
                return Option.liftPredicate(fits, Array.isArrayNonEmpty).pipe(
                    Option.map(Array.max(BY_FIT)),
                    Option.zipWith(gap.pipe(Option.orElse(() => floor)), (fit, kept) => ({ kerning: Math.min(kept - fit.gap, stated), rise: fit.rise })),
                );
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spacing = (face: Face, { synthesis, style, script }: Subject) => {
    const { dual, right, left } = Record.map({ dual: JoiningType.DualJoining, right: JoiningType.RightJoining, left: JoiningType.LeftJoining }, (type) => Joining.letters(type).filter((letter) => face.covers(letter) && ScriptRun.of(letter).some(({ code }) => code === script)));
    const font = Variations.font(face, style, synthesis);
    const shape = (text: string) => ShapedText.of(font, ShapedText.Run.make({ text }), style);
    const glyphs = (text: string) => new Set(shape(text).glyphs.map(Struct.get('glyph')));
    const bearings = (forms: readonly string[], side: Pair['side']) => forms.map((form) => BEARINGS[side].of(Profile.of(shape(form), font))).filter((bearing) => bearing >= 0 && globalThis.Number.isFinite(bearing));
    const floors = new Map<Pair['side'], Option.Option<number>>();
    return {
        joined: dual.some((letter) => !glyphs(letter.repeat(3)).isSubsetOf(glyphs(letter))),
        floor: (side: Pair['side']) =>
            floors.getOrInsertComputed(side, () => {
                const gaps = Array.sort(
                    Array.cartesianWith(
                        bearings(
                            right.flatMap((letter) => [letter, `${ZWJ}${letter}`]),
                            side,
                        ),
                        bearings([...dual, ...right, ...left, ...[...dual, ...left].map((letter) => `${letter}${ZWJ}`)], BEARINGS[side].facing),
                        Number.sum,
                    ),
                    Order.Number,
                );
                return Option.zipWith(Array.get(gaps, Math.floor((gaps.length - 1) / 2)), Array.get(gaps, Math.ceil((gaps.length - 1) / 2)), (low, high) => (low + high) / 2);
            }),
    };
};
const SPACINGS = new WeakMap<Face, MutableHashMap.MutableHashMap<Subject, ReturnType<typeof spacing>>>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { JoinKerning };
