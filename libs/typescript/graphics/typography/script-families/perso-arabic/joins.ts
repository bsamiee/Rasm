import { Array, Effect, Option, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { JoiningGroup, JoiningType } from 'icu';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = /\p{L}/gu;
const UNJOINED = new Set([JoiningType.NonJoining, JoiningType.Transparent]);
const JOINS_FORWARD = new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]);
const JOINS_BACKWARD = new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeJoin = ({ offset, open }: { readonly offset: number; readonly open: Option.Option<number> }): Option.Option<Span> => Option.map(open, (start) => Span.make({ start, end: offset }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const ArabicJoins = {
    Group: Schema.String.annotate({ description: 'ICU joining group (Beh, FarsiYeh)' }).pipe(
        Schema.decodeTo(Schema.instanceOf(JoiningGroup), {
            decode: SchemaGetter.transformEffect((name: string, options) => Option.fromNullishOr(JoiningGroup.tryFromStr(name)).pipe(Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'an ICU joining group' }, name, options)))),
            encode: SchemaGetter.transform((group: JoiningGroup) => group.value),
        }),
    ),
    find: (text: string, word: Span) => {
        const [ending, joins] = Array.mapAccum(word.slice(text), { offset: word.start, open: Option.none<number>(), previous: JoiningType.NonJoining }, (state, character) => {
            const type = JoiningType.forChar(character.codePointAt(0) ?? 0);
            const transparent = type === JoiningType.Transparent;
            const continuing = Option.isSome(state.open) && (transparent || (JOINS_FORWARD.has(state.previous) && JOINS_BACKWARD.has(type)));
            const next = { offset: state.offset + character.length, previous: transparent ? state.previous : type };
            return continuing ? ([{ ...next, open: state.open }, Option.none<Span>()] as const) : ([{ ...next, open: UNJOINED.has(type) ? Option.none() : Option.some(state.offset) }, closeJoin(state)] as const);
        });
        return Array.getSomes([...joins, closeJoin(ending)]);
    },
    groups: (text: string) =>
        text
            .matchAll(LETTERS)
            .map((letter) => ({ offset: letter.index, group: JoiningGroup.forChar(letter[0].codePointAt(0) ?? 0) }))
            .toArray(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ArabicJoins };
