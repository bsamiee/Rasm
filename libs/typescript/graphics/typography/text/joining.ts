import { Array, Effect, Function, Option, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { CodePointMapData8, CodePointSetData, JoiningGroup, JoiningType, Script, ScriptWithExtensions } from 'icu';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = /\p{L}/gu;
const UNJOINED = new Set([JoiningType.NonJoining, JoiningType.Transparent]);
const JOINS_FORWARD = new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]);
const JOINS_BACKWARD = new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]);
const TYPES = CodePointMapData8.createJoiningType();
const EXTENDER = CodePointSetData.createExtender();
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeJoin = ({ offset, open }: { readonly offset: number; readonly open: Option.Option<number> }): Option.Option<Span> => Option.map(open, (start) => Span.make({ start, end: offset }));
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
        const [ending, joins] = Array.mapAccum(word.slice(text), { offset: word.start, open: Option.none<number>(), previous: JoiningType.NonJoining }, (state, character) => {
            const type = JoiningType.forChar(character.codePointAt(0) ?? 0);
            const transparent = type === JoiningType.Transparent;
            const continuing = Option.isSome(state.open) && (transparent || (JOINS_FORWARD.has(state.previous) && JOINS_BACKWARD.has(type)));
            const next = { offset: state.offset + character.length, previous: transparent ? state.previous : type };
            return continuing ? ([{ ...next, open: state.open }, Option.none<Span>()] as const) : ([{ ...next, open: UNJOINED.has(type) ? Option.none() : Option.some(state.offset) }, closeJoin(state)] as const);
        });
        return Array.getSomes([...joins, closeJoin(ending)]);
    },
    groups: (text: string): readonly { readonly offset: number; readonly group: JoiningGroup }[] =>
        text
            .matchAll(LETTERS)
            .map((letter) => ({ offset: letter.index, group: JoiningGroup.forChar(letter[0].codePointAt(0) ?? 0) }))
            .toArray(),
    letters: Function.memoize((type: JoiningType): readonly string[] =>
        codePoints(type)
            .map((codePoint) => String.fromCodePoint(codePoint))
            .filter((letter) => ScriptRun.of(letter).some(({ spacing }) => spacing === 'cursive')),
    ),
    extender: (script: ScriptRun['code']): Option.Option<number> => Option.flatMap(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => Array.head(codePoints(JoiningType.JoinCausing).filter((codePoint) => EXTENDER.contains(codePoint) && EXTENSIONS.hasScript(codePoint, decoded.toIntegerValue())))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Joining };
