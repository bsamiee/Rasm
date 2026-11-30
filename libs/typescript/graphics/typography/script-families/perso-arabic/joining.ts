import { Array, Effect, Option, Order, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { CodePointMapData8, JoiningGroup, JoiningType } from 'icu';
import { TypographyError } from '#/font/error';
import type { Face } from '#/font/face';
import type { Calibration, KerningBehavior } from '#/script-families/behavior';
import { ScriptFamily } from '#/script-families/script-family';
import { Profile } from '#/shaping/profile';
import { Span } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

interface JoiningState {
    readonly offset: number;
    readonly joins: readonly Span[];
    readonly open: Option.Option<number>;
    readonly previous: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = /\p{L}/gu;
const LONE_PUNCTUATION = /^\p{P}$/u;
const UNJOINED = new Set([JoiningType.NonJoining, JoiningType.Transparent]);
const JOINS_FORWARD = new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]);
const JOINS_BACKWARD = new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]);
const DUAL_JOINING = Array.unfold(CodePointMapData8.createJoiningType().iterRangesForValue(JoiningType.DualJoining.toIntegerValue()), (ranges) =>
    Option.map(
        Option.liftPredicate(ranges.next(), ({ done }) => !done),
        (range) => [range, ranges] as const,
    ),
)
    .flatMap(({ start, end }) => Array.range(start, end))
    .map((point) => String.fromCodePoint(point))
    .filter((letter) => Option.contains(ScriptFamily.of(letter), 'perso-arabic'));
const BY_FIT = Order.mapInput(Order.Tuple([Order.Number, Order.flip(Order.Number)]), ({ gap, rise }: { readonly gap: number; readonly rise: number }) => [gap - Math.abs(rise), Math.abs(rise)] as const);

// --- [MODELS] --------------------------------------------------------------------------

const JoiningGroupName = Schema.String.annotate({ description: 'ICU joining group name (Beh, FarsiYeh)' }).pipe(
    Schema.decodeTo(Schema.instanceOf(JoiningGroup), {
        decode: SchemaGetter.transformEffect((name: string, options) => Effect.fromOption(Option.fromNullOr(JoiningGroup.tryFromStr(name)), () => new SchemaIssue.InvalidValue({ message: `No joining group named ${name}` }, name, options))),
        encode: SchemaGetter.transform((group: JoiningGroup) => group.value),
    }),
);
const Boundary = Schema.Struct({
    slant: Schema.Finite.annotate({ description: 'Em from foot to top, positive toward preceding join' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    top: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face ascender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    foot: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Height in em, face descender when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}).check(Schema.makeFilter(({ top, foot }) => !Option.exists(Option.all([top, foot]), ([upper, lower]) => upper <= lower), { description: 'top above foot' }));
const Rule = Schema.Struct({
    side: Schema.Literals(['following', 'preceding']).annotate({ description: 'Join the groups test, the first two letters of its word from the join when following, its last letter when preceding' }),
    groups: Schema.Array(JoiningGroupName),
    boundary: Boundary.annotate({ description: 'Line moved to touch the preceding join from the gap side' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.sync(() => Boundary.make({})))),
    correction: Schema.Finite.annotate({ description: 'Em added to the gap the join closes to' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
});
const Fallback = Rule.mapFields(Struct.omit(['side', 'groups']));
const JoinKerning = Schema.Struct({
    rows: Schema.Array(Rule).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    fallback: Fallback.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.sync(() => Fallback.make({})))),
    rise: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))
        .annotate({ description: 'Most em the following join may shift up or down to nest closer, at the shift closing the most gap net of its own height, 0 keeping one baseline' })
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
}).annotate({ description: 'Perso-Arabic join kerning, the gap between cursive joins closed to a boundary by joining group rows, first matching row winning, fallback otherwise, never looser than the face kerning' });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOINS]

const letters = (text: string) => text.matchAll(LETTERS).map(({ 0: letter, index: offset }) => ({ offset, point: letter.codePointAt(0) ?? 0 }));
const closedJoins = ({ offset, joins: closed, open }: JoiningState): readonly Span[] => [...closed, ...Option.toArray(Option.map(open, (start) => Span.make({ start, end: offset })))];
const joiningStep = (state: JoiningState, character: string): JoiningState => {
    const point = character.codePointAt(0) ?? 0;
    const type = JoiningType.forChar(point);
    const transparent = type === JoiningType.Transparent;
    const joining = transparent || (JOINS_FORWARD.has(JoiningType.forChar(state.previous)) && JOINS_BACKWARD.has(type));
    return {
        offset: state.offset + character.length,
        ...(Option.isSome(state.open) && joining ? { joins: state.joins, open: state.open } : { joins: closedJoins(state), open: UNJOINED.has(type) ? Option.none() : Option.some(state.offset) }),
        previous: transparent ? state.previous : point,
    };
};
const joins = (text: string, word: Span) => closedJoins(Array.fromIterable(word.slice(text)).reduce<JoiningState>(joiningStep, { offset: word.start, joins: [], open: Option.none(), previous: 0 }));
const joiningGroups = (text: string) =>
    letters(text)
        .map(({ offset, point }) => ({ offset, group: JoiningGroup.forChar(point) }))
        .toArray();

// --- [KERNING]

const nest: Calibration['kern'] = ({ text, preceding, following, left, right, side, stated }, { joins: { rows, fallback, rise } }) => {
    if (LONE_PUNCTUATION.test(following.span.slice(text))) {
        return Option.none();
    }
    const named = { following: Array.take(joiningGroups(text.slice(following.span.start, following.word.end)), 2), preceding: Array.takeRight(joiningGroups(preceding.span.slice(text)), 1) };
    const { boundary, correction } = Array.findFirst(rows, (row) => named[row.side].some(({ group }) => row.groups.includes(group))).pipe(Option.getOrElse(() => fallback));
    const { ascender, descender } = preceding.face.metrics.extents.horizontal;
    const bounded = (side === 'right' ? left : right).bounded(side, { slant: boundary.slant, top: Option.getOrElse(boundary.top, () => ascender), foot: Option.getOrElse(boundary.foot, () => descender) });
    const [placedLeft, placedRight] = side === 'right' ? [bounded, right] : [left, bounded];
    const reach = Math.round(rise * left.bandsPerEm);
    const fits = Array.filterMap(Array.range(-reach, reach), (lift) => {
        const gaps = [...Profile.gaps(placedLeft, placedRight, { following: side, rise: lift }).values()];
        return Array.isArrayNonEmpty(gaps) ? Result.succeed({ gap: Array.min(gaps, Order.Number), rise: lift / left.bandsPerEm }) : Result.failVoid;
    });
    return Option.liftPredicate(fits, Array.isArrayNonEmpty).pipe(
        Option.map(Array.max(BY_FIT)),
        Option.map(({ gap, rise: lifted }) => ({ kerning: Math.min(-correction - gap, stated), rise: lifted })),
    );
};
const drawsJoins = (face: Face) =>
    DUAL_JOINING.filter((letter) => face.draws(letter)).some((letter) => {
        const glyphs = (count: number) => new Set(ShapedText.of(face, ShapedText.Run.make({ text: letter.repeat(count) })).glyphs.map(Struct.get('glyph')));
        return !glyphs(3).isSubsetOf(glyphs(1));
    });
const joinKerning: KerningBehavior = {
    units: (text, word) =>
        Array.window([word.start, ...joins(text, word).flatMap((join) => [join.start, join.end]), word.end], 2)
            .map(([start, end]) => Span.make({ start, end }))
            .filter((span, at) => at % 2 === 1 || LONE_PUNCTUATION.test(span.slice(text))),
    separators: /^[\p{Zs}\u{200C}]?$/u,
    calibrate: (face) =>
        Effect.succeed({ fit: Option.none(), kern: nest }).pipe(
            Effect.filterOrFail(
                () => drawsJoins(face),
                () => TypographyError.unsupported(`Arabic joins of ${Option.getOrElse(Option.firstSomeOf([face.postscriptName, face.fullName, face.family]), () => 'unnamed face')}`),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { JoinKerning, joinKerning, JoiningGroupName, joiningGroups, joins };
