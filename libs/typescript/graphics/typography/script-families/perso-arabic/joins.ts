import { Array, Option } from 'effect';
import { JoiningGroup, JoiningType } from 'icu';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

interface JoiningState {
    readonly offset: number;
    readonly open: Option.Option<number>;
    readonly previous: JoiningType;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LETTERS = /\p{L}/gu;
const UNJOINED = new Set([JoiningType.NonJoining, JoiningType.Transparent]);
const JOINS_FORWARD = new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]);
const JOINS_BACKWARD = new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeJoin = ({ offset, open }: JoiningState): Option.Option<Span> => Option.map(open, (start) => Span.make({ start, end: offset }));
const joiningStep = (state: JoiningState, character: string): readonly [JoiningState, Option.Option<Span>] => {
    const type = JoiningType.forChar(character.codePointAt(0) ?? 0);
    const transparent = type === JoiningType.Transparent;
    const continuing = Option.isSome(state.open) && (transparent || (JOINS_FORWARD.has(state.previous) && JOINS_BACKWARD.has(type)));
    const next = { offset: state.offset + character.length, previous: transparent ? state.previous : type };
    return continuing ? [{ ...next, open: state.open }, Option.none()] : [{ ...next, open: UNJOINED.has(type) ? Option.none() : Option.some(state.offset) }, closeJoin(state)];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ArabicJoins = {
    find: (text: string, word: Span) => {
        const [ending, joins] = Array.mapAccum(word.slice(text), { offset: word.start, open: Option.none(), previous: JoiningType.NonJoining }, joiningStep);
        return Array.getSomes([...joins, closeJoin(ending)]);
    },
    groups: (text: string) =>
        text
            .matchAll(LETTERS)
            .map(({ 0: letter, index: offset }) => ({ offset, group: JoiningGroup.forChar(letter.codePointAt(0) ?? 0) }))
            .toArray(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ArabicJoins };
