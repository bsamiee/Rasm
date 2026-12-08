import { Array, Effect, Function, Option, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { CodePointMapData8, CodePointSetData, GeneralCategoryGroup, JoiningGroup, JoiningType, Script, ScriptWithExtensions } from 'icu';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODE_POINTS = /./gsu;
const JOINS_FORWARD = new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]);
const JOINS_BACKWARD = new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]);
const TYPES = CodePointMapData8.createJoiningType();
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const EXTENDER = CodePointSetData.createExtender();
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

const codePoints = Function.memoize((type: JoiningType): readonly number[] =>
    Array.unfold(TYPES.iterRangesForValue(type.toIntegerValue()), (ranges) => {
        const next = ranges.next();
        return next.done ? Option.none() : Option.some([Array.range(next.start, next.end), ranges] as const);
    }).flat(),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Joining = {
    Group: Schema.String.annotate({ description: 'ICU joining group (Beh, FarsiYeh)' }).pipe(
        Schema.decodeTo(Schema.instanceOf(JoiningGroup), {
            decode: SchemaGetter.transformEffect((name: string, options) => Option.fromNullishOr(JoiningGroup.tryFromStr(name)).pipe(Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'an ICU joining group' }, name, options)))),
            encode: SchemaGetter.transform((group: JoiningGroup) => group.value),
        }),
    ),
    joins: (text: string, word: Span): readonly Span[] => {
        const [, ends] = Array.mapAccum(word.slice(text), { offset: word.start, open: Option.none<number>(), previous: JoiningType.NonJoining }, (state, character) => {
            const type = JoiningType.forChar(character.codePointAt(0) ?? 0);
            const transparent = type === JoiningType.Transparent;
            const end = state.offset + character.length;
            const open = Option.isSome(state.open) && (transparent || (JOINS_FORWARD.has(state.previous) && JOINS_BACKWARD.has(type))) ? state.open : Option.liftPredicate(state.offset, () => JOINS_FORWARD.has(type) || JOINS_BACKWARD.has(type));
            return [{ offset: end, open, previous: transparent ? state.previous : type }, Option.map(open, (start) => [start, end] as const)] as const;
        });
        return new Map(Array.getSomes(ends))
            .entries()
            .map(([start, end]) => Span.make({ start, end }))
            .toArray();
    },
    groups: (text: string): readonly { readonly offset: number; readonly group: JoiningGroup }[] =>
        text
            .matchAll(CODE_POINTS)
            .filter((character) => LETTERS.contains(character[0].codePointAt(0) ?? 0))
            .map((letter) => ({ offset: letter.index, group: JoiningGroup.forChar(letter[0].codePointAt(0) ?? 0) }))
            .toArray(),
    letters: Function.memoize((type: JoiningType): readonly string[] =>
        codePoints(type)
            .filter((codePoint) => LETTERS.contains(codePoint))
            .map((codePoint) => String.fromCodePoint(codePoint))
            .filter((letter) => ScriptRun.of(letter).some(({ spacing }) => spacing === 'cursive')),
    ),
    extender: (script: ScriptRun['code']): Option.Option<number> => Option.flatMap(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => Array.findFirst(codePoints(JoiningType.JoinCausing), (codePoint) => EXTENDER.contains(codePoint) && EXTENSIONS.hasScript(codePoint, decoded.toIntegerValue()))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Joining };
