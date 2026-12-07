import { Array, Effect, Option, Order, Result, Schema, Struct } from 'effect';
import { CodePointMapData8, JoiningType } from 'icu';
import { TypographyError } from '#/errors';
import type { ScriptKerning } from '#/script-families/kerning';
import { ArabicJoins } from '#/script-families/perso-arabic/joins';
import { ScriptFamily } from '#/script-families/script-family';
import { Profile } from '#/shaping/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LONE_PUNCTUATION = /^\p{P}$/u;
const LETTERS = new WeakMap<JoiningType, readonly string[]>();
const BY_FIT = Order.mapInput(Order.Tuple([Order.Number, Order.flip(Order.Number)]), ({ gap, rise }: { readonly gap: number; readonly rise: number }) => [gap - Math.abs(rise), Math.abs(rise)] as const);

// --- [MODELS] --------------------------------------------------------------------------

const Boundary = Schema.Struct({
    slant: Schema.Finite.annotate({ description: 'Em from foot to top, positive toward preceding join' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    top: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face ascender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    foot: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face descender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
})
    .annotate({ description: 'Line in preceding join em, moved to touch its outline from the gap side' })
    .check(Schema.makeFilter(({ top, foot }) => Option.match(Option.all([top, foot]), { onNone: () => true, onSome: ([upper, lower]) => lower < upper }), { expected: 'foot < top' }));
const Rule = Schema.Struct({
    side: Schema.Literals(['following', 'preceding']).annotate({ description: 'Letters groups match: first two of following join or last of preceding join' }),
    groups: Schema.Array(ArabicJoins.Group),
    boundary: Boundary.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(Boundary.make({})))),
    correction: Schema.Finite.annotate({ description: 'Em join closes past its boundary, negative leaves a gap' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
});
class Joining extends Schema.Class<Joining, { readonly brand: unique symbol }>('Joining')(
    Schema.Struct({
        rows: Schema.Array(Rule).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        fallback: Rule.mapFields(Struct.omit(['side', 'groups'])).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({ boundary: Boundary.make({}), correction: 0 }))),
        rise: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))
            .annotate({ description: 'Most em following join shifts up or down to nest closer, 0 keeps one baseline' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    }).annotate({ description: 'Gap between Perso-Arabic joins closes to boundary of first matching row or fallback, never looser than face kerning' }),
) {
    static readonly kerning: ScriptKerning = {
        units: (text, word) =>
            Array.window([word.start, ...ArabicJoins.find(text, word).flatMap((join) => [join.start, join.end]), word.end], 2)
                .map(([start, end]) => Span.make({ start, end }))
                .filter((span, at) => at % 2 === 1 || LONE_PUNCTUATION.test(span.slice(text))),
        separators: /^[\p{Zs}\u{200C}]?$/u,
        calibrate: (face) =>
            LETTERS.getOrInsertComputed(JoiningType.DualJoining, (type) =>
                Array.unfold(CodePointMapData8.createJoiningType().iterRangesForValue(type.toIntegerValue()), (ranges) => {
                    const next = ranges.next();
                    return next.done ? Option.none() : Option.some([next, ranges] as const);
                })
                    .flatMap(({ start, end }) => (start <= end ? Array.range(start, end) : []))
                    .map((point) => String.fromCodePoint(point))
                    .filter((letter) => Option.contains(ScriptFamily.of(letter), 'perso-arabic')),
            ).some((letter) => face.draws(letter) && !new Set(ShapedText.of(face, ShapedText.Run.make({ text: letter.repeat(3) })).glyphs.map(Struct.get('glyph'))).isSubsetOf(new Set(ShapedText.of(face, ShapedText.Run.make({ text: letter })).glyphs.map(Struct.get('glyph')))))
                ? Effect.succeed({ fit: Option.none(), kern: (pair, { joins }) => joins.kern(pair) })
                : TypographyError.unsupported(`Perso-Arabic joins of ${Option.getOrElse(Option.firstSomeOf([face.postscriptName, face.fullName, face.family]), () => 'unnamed face')}`),
    };

    kern({ text, preceding, following, left, right, side, stated, scale }: Parameters<Effect.Success<ReturnType<ScriptKerning['calibrate']>>['kern']>[0]) {
        return Option.liftPredicate(following.span.slice(text), (unit) => !LONE_PUNCTUATION.test(unit)).pipe(
            Option.flatMap(() => {
                const named = { following: new Set(Array.take(ArabicJoins.groups(text.slice(following.span.start, following.word.end)), 2).map(Struct.get('group'))), preceding: new Set(Array.takeRight(ArabicJoins.groups(preceding.span.slice(text)), 1).map(Struct.get('group'))) };
                const { boundary, correction } = Array.findFirst(this.rows, (row) => !named[row.side].isDisjointFrom(new Set(row.groups))).pipe(Option.getOrElse(() => this.fallback));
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
                    Option.map(({ gap, rise }) => ({ kerning: Math.min(-correction - gap, stated), rise })),
                );
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Joining };
