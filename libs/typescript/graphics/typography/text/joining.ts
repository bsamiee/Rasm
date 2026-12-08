import { Array, Effect, Function, Option, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { CodePointMapData8, CodePointSetData, GeneralCategoryGroup, JoiningGroup, JoiningType, Script, ScriptWithExtensions } from 'icu';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const JOINS = { following: new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]), preceding: new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]) } as const;
const JOINING = JOINS.following.union(JOINS.preceding);
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const JOIN_CONTROLS = CodePointSetData.createJoinControl();
const EXTENDER = CodePointSetData.createExtender();
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeJoin = ({ offset, open }: { readonly offset: number; readonly open: Option.Option<number> }): Option.Option<Span> => Option.map(open, (start) => Span.make({ start, end: offset }));
const codePoints = Function.memoize((type: JoiningType): readonly number[] =>
    Array.unfold(CodePointMapData8.createJoiningType().iterRangesForValue(type.toIntegerValue()), (ranges) => {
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
        const [ending, joins] = Array.mapAccum(word.slice(text), { offset: word.start, open: Option.none<number>(), previous: JoiningType.NonJoining }, (state, character) => {
            const type = JoiningType.forChar(character.codePointAt(0) ?? 0);
            const transparent = type === JoiningType.Transparent;
            const continuing = Option.isSome(state.open) && (transparent || (JOINS.following.has(state.previous) && JOINS.preceding.has(type)));
            return [{ offset: state.offset + character.length, open: continuing ? state.open : Option.liftPredicate(state.offset, () => JOINING.has(type)), previous: transparent ? state.previous : type }, continuing ? Option.none() : closeJoin(state)] as const;
        });
        return Array.getSomes([...joins, closeJoin(ending)]);
    },
    groups: (text: string): readonly { readonly offset: number; readonly group: JoiningGroup }[] =>
        text
            .matchAll(/./gsu)
            .map((character) => ({ offset: character.index, codePoint: character[0].codePointAt(0) ?? 0 }))
            .filter(({ codePoint }) => JOINING.has(JoiningType.forChar(codePoint)) && !JOIN_CONTROLS.contains(codePoint))
            .map(({ offset, codePoint }) => ({ offset, group: JoiningGroup.forChar(codePoint) }))
            .toArray(),
    letters: Function.memoize((type: JoiningType): readonly string[] =>
        codePoints(type)
            .filter((codePoint) => LETTERS.contains(codePoint) && ScriptRun.of(String.fromCodePoint(codePoint)).some(({ spacing }) => spacing === 'cursive'))
            .map((codePoint) => String.fromCodePoint(codePoint)),
    ),
    extender: (script: ScriptRun['code']): Option.Option<number> => Option.flatMap(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => Array.findFirst(codePoints(JoiningType.JoinCausing), (codePoint) => EXTENDER.contains(codePoint) && EXTENSIONS.hasScript(codePoint, decoded.toIntegerValue()))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Joining };
