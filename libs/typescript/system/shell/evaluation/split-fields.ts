import { Array, Chunk, Filter, HashSet, Iterable, Option, Predicate } from 'effect';
import type { WordPart } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';
import { Token } from '#/evaluation/token';

// --- [VALUES] --------------------------------------------------------------------------

const blank: Draft = { segments: Chunk.empty(), certain: false };
const start: Splitting = { fields: Chunk.empty(), current: blank, edge: 'Start', exact: true };

// --- [TYPES] ---------------------------------------------------------------------------

type Segment = Extract<Token, { readonly _tag: 'Text' | 'Unknown' }>;
type Draft = { readonly segments: Chunk.Chunk<Segment>; readonly certain: boolean };
type Splitting = { readonly fields: Chunk.Chunk<Draft>; readonly current: Draft; readonly edge: 'Field' | 'Start' | 'Closed' | 'Separated'; readonly exact: boolean };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

const scatters = (segment: Segment) => segment._tag === 'Unknown' && segment.many;
const append = ({ fields, current, exact }: Splitting, segment: Segment): Splitting => {
    const many = scatters(segment);
    const sure = segment._tag === 'Text' || segment.certain;
    const segments = Chunk.append(current.segments, segment);
    const parted = many ? Chunk.isNonEmpty(current.segments) : current.segments.pipe(Chunk.last, Option.exists(scatters));
    return { fields: parted ? Chunk.append(fields, many ? { segments, certain: true } : current) : fields, current: { segments: parted && many ? Chunk.of(segment) : segments, certain: sure || (current.certain && !parted) }, edge: 'Field', exact: exact && !many };
};
const end = (state: Splitting, space: boolean, nulls = true): Splitting => {
    const { fields, current, edge, exact } = state;
    const next = space && edge !== 'Closed' ? 'Separated' : edge;
    return edge === 'Field' ? { fields: nulls || Chunk.isNonEmpty(current.segments) ? Chunk.append(fields, current) : fields, current: blank, edge: space ? 'Closed' : 'Start', exact: exact && current.certain } : { ...state, edge: space ? next : 'Start' };
};
const push = (state: Splitting): Splitting => ({ ...state, fields: Chunk.append(state.fields, { ...state.current, certain: true }), current: blank, edge: 'Start' });
const delimit = (state: Splitting): Splitting => ({ ...(state.edge === 'Closed' ? state : push(state)), edge: 'Separated' });

// --- [WORDS]

const isEmptyQuote = (part: WordPart) => (part.type === 'SglQuoted' && !part.dollar && part.value === '') || (part.type === 'DblQuoted' && part.parts.length === 0);
const endsInList = (part: WordPart): boolean => (part.type === 'ParamExp' && part.param?.value === '@') || (part.type === 'DblQuoted' && Option.exists(Array.last(part.parts), endsInList));

const splitFields = (tokens: readonly Token[], parts: readonly WordPart[], { separators, dialect }: Pick<Scope, 'separators' | 'dialect'>): { readonly fields: readonly (readonly Segment[])[]; readonly exact: boolean } => {
    const glue = Option.match(separators, { onNone: () => Option.some(' '), onSome: Iterable.head });
    const closing = Option.exists(Array.last(parts), isEmptyQuote) && !Option.exists(Array.findLast(parts, Predicate.not(isEmptyQuote)), endsInList);
    const space = (state: Splitting) => end(state, true, dialect.supports('leadingNulls'));
    const scan = (state: Splitting, token: Extract<Token, { readonly _tag: 'Text' }>, by: string, hard: boolean): Splitting => {
        const [white, delimiters] = Array.partition(
            by,
            Filter.fromPredicate((character) => ' \t\n'.includes(character)),
        ).map((characters) => characters.map(RegExp.escape).join(''));
        const runs = token.text.matchAll(new RegExp(`(?<space>[${white}]+)|(?<delimiter>[${delimiters}])|[^${white}${delimiters}]+`, 'gu'));
        return runs.reduce((next, { 0: text, groups: { space: run, delimiter } = {} }) => {
            const spaced = hard ? Iterable.reduce(Iterable.replicate(undefined, text.length), next, delimit) : space(next);
            const parted = delimiter === undefined ? spaced : delimit(next);
            return run === undefined && delimiter === undefined ? append(next, { ...token, text }) : parted;
        }, state);
    };
    const write = (state: Splitting, token: Extract<Token, { readonly _tag: 'Text' }>, literal: boolean, hard: boolean): Splitting => {
        const trailing = literal ? 'nulls' : 'expandedNulls';
        const holdsNull = token.quoted && !token.split && dialect.supports(state.edge === 'Field' || state.edge === 'Start' ? 'leadingNulls' : trailing);
        const empty: Splitting = holdsNull ? { ...state, current: { ...state.current, certain: true }, edge: 'Field' } : state;
        const split = () => Option.match(separators, { onNone: () => append(state, Token.Unknown({ origins: HashSet.make(Origin.Variable({ name: 'IFS', origins: HashSet.empty() })), certain: false, many: true })), onSome: (by) => scan(state, token, by, hard) });
        const written = token.split ? split : () => append(state, token);
        return token.text === '' ? empty : written();
    };
    const { fields: last, listed } = tokens.reduce(
        (held, token, at) => {
            const lone = token._tag === 'Items' && token.items.length === 1 && token.items[0] === '';
            const isSplit = token._tag === 'Break' || (token._tag === 'Text' && token.split);
            const starts = isSplit && token._tag === 'Text' && !held.joined;
            const hard = isSplit && (starts ? held.listed && !dialect.supports('listSpaces') : held.hard);
            const literal = at === tokens.length - 1 && closing;
            const state = held.fields;
            const leaks = held.open && lone && !dialect.supports('adjacentNulls');
            const read = Token.$match({
                Unknown: (segment) => append(state, segment),
                Text: (text) => write(state, text, literal, hard),
                Break: ({ split }) => {
                    const joined = split && dialect.supports('ifsJoin') ? glue : Option.none();
                    const spaced = () => (hard ? delimit(state) : space(state));
                    return Option.match(hard ? Option.none() : joined, { onNone: spaced, onSome: (text) => write(state, Token.Text({ text, quoted: false, split: true, glob: false, secret: false }), literal, hard) });
                },
                Items: ({ items, spread }) => {
                    const preserve = !spread || dialect.supports('listNulls');
                    return items.reduce((prior, text, index) => {
                        const parted = preserve ? end(prior, false) : push(prior);
                        const next = index === 0 ? prior : parted;
                        return preserve || text !== '' ? append(next, Token.Text({ text, quoted: true, split: false, glob: false, secret: false })) : next;
                    }, state);
                },
            });
            return {
                open: lone || (held.open && token._tag === 'Text' && token.text === ''),
                listed: token._tag === 'Items' && token.spread ? token.items.length > 0 : held.listed && !starts,
                hard,
                joined: token._tag === 'Break',
                fields: leaks ? append(state, Token.Unknown({ origins: HashSet.make(Origin.Bytes()), certain: true, many: false })) : read(token),
            };
        },
        { open: false, listed: false, hard: false, joined: false, fields: start },
    );
    const isOpen = last.edge === 'Field';
    const fields = isOpen || (listed && !dialect.supports('listNulls')) ? Chunk.append(last.fields, last.current) : last.fields;
    const isNull = Chunk.isEmpty(fields) && tokens.every((token) => token._tag === 'Text' && token.text === '') && tokens.some((token) => token._tag === 'Text' && token.quoted);
    return { fields: isNull ? [[]] : Chunk.toReadonlyArray(fields).map(({ segments }) => Chunk.toReadonlyArray(segments)), exact: last.exact && (!isOpen || last.current.certain) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { splitFields };
