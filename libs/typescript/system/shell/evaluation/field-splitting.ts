import { Array, Chunk, Filter, HashSet, Iterable, Option, Predicate, Struct } from 'effect';
import type { WordPart } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

type Text = { readonly text: string; readonly quoted: boolean; readonly split: boolean; readonly glob: boolean; readonly secret: boolean };
type Segment = Text | { readonly origins: HashSet.HashSet<Origin>; readonly certain: boolean; readonly isMultiple: boolean };
type Items = Omit<Text, 'text'> & { readonly items: readonly string[]; readonly spread: boolean };
type Splitting = { readonly fields: Chunk.Chunk<Chunk.Chunk<Segment>>; readonly current: Chunk.Chunk<Segment>; readonly edge: 'Field' | 'Start' | 'Closed' | 'Separated' | 'Delimiter'; readonly certain: boolean; readonly exact: boolean };

class FieldSplitting {
    readonly #scope: Pick<Scope, 'dialect' | 'separators'>;

    constructor(scope: Pick<Scope, 'dialect' | 'separators'>) {
        this.#scope = scope;
    }

    read(record: readonly { readonly character: string; readonly quoted: boolean }[], count?: number): Option.Option<readonly string[]> {
        const { dialect, separators } = this.#scope;
        return Option.map(separators, (by) => {
            const { space, delimiter } = separatorsOf(by, dialect.isZsh);
            const spaces = new RegExp(space, 'v');
            const leading = Array.dropWhile(record, ({ character, quoted }) => !quoted && spaces.test(character));
            const groups = Iterable.groupWith(leading, (left, right) => left.quoted === right.quoted);
            const breaks = new RegExp(`${space}*${delimiter}${space}*|${space}+`, 'gv');
            const [size, pieces] = Array.mapAccum(groups, 0, (offset, group) => {
                const text = group.map(Struct.get('character')).join('');
                const [{ quoted }] = group;
                const bounds = quoted
                    ? []
                    : text
                          .matchAll(breaks)
                          .map(({ index, 0: match }) => [offset + index, offset + index + match.length] as const)
                          .toArray();
                return [offset + text.length, { text, quoted, bounds }] as const;
            });
            const source = pieces.map(Struct.get('text')).join('');
            const last = pieces.at(-1);
            const trimmed = last?.quoted === false ? size - (new RegExp(`(?<!${space})${space}+$`, 'v').exec(last.text)?.[0].length ?? 0) : size;
            const cuts = pieces.flatMap(Struct.get('bounds'));
            const spans = dialect.isZsh || (cuts.at(-1)?.[1] ?? 0) < size ? [...cuts, [size, size] as const] : cuts;
            return spans.slice(0, count).map(([until, next], index) => source.slice(spans[index - 1]?.[1] ?? 0, index + 1 === count && (dialect.isZsh || next < size) ? trimmed : until));
        });
    }

    expand(tokens: readonly (Segment | Items)[], parts: readonly WordPart[]): { readonly fields: readonly (readonly Segment[])[]; readonly exact: boolean } {
        const { dialect, separators } = this.#scope;
        const isClosing = Option.exists(Array.last(parts), isEmptyQuote) && !Option.exists(Array.findLast(parts, Predicate.not(isEmptyQuote)), endsInList);
        const space = (splitting: Splitting) => end(splitting, true, dialect.supports('leadingNulls'));
        const hasSplits = tokens.some((token) => 'split' in token && token.split);
        const runs = hasSplits ? Option.map(separators, (by) => separatorsOf(by, dialect.isZsh).runs()) : Option.none();
        const scan = (from: Splitting, token: Text, pattern: RegExp, isDelimiter: boolean): Splitting => {
            const initial = dialect.isZsh && from.edge === 'Closed' ? { ...from, edge: 'Separated' as const } : from;
            const after = token.text.matchAll(pattern).reduce((splitting, { 0: text, groups }) => {
                const boundary = () => (groups?.['space'] === undefined || isDelimiter ? Iterable.reduce(text, splitting, delimit) : space(splitting));
                return groups?.['text'] === undefined ? boundary() : append(splitting, { ...token, text });
            }, initial);
            return dialect.isZsh && after.edge === 'Delimiter' ? { ...after, certain: true, edge: 'Field' } : after;
        };
        const write = (splitting: Splitting, token: Text, literal: boolean, isDelimiter: boolean): Splitting => {
            const trailing = literal ? 'nulls' : 'expandedNulls';
            const holdsNull = token.quoted && !token.split && dialect.supports(splitting.edge === 'Field' || splitting.edge === 'Start' ? 'leadingNulls' : trailing);
            const empty: Splitting = holdsNull ? { ...splitting, certain: true, edge: 'Field' } : splitting;
            const nonEmpty = () =>
                token.split ? Option.match(runs, { onNone: () => append(splitting, { origins: HashSet.make(Origin.Variable({ name: 'IFS', origins: HashSet.empty() })), certain: false, isMultiple: true }), onSome: (pattern) => scan(splitting, token, pattern, isDelimiter) }) : append(splitting, token);
            return token.text === '' ? empty : nonEmpty();
        };
        const list = (from: Splitting, token: Items, isDelimiter: boolean): Splitting => {
            const { items, spread, quoted, split, glob, secret } = token;
            const keepsNulls = !spread || dialect.supports('listNulls');
            const quotedBoundary = (state: Splitting) => (keepsNulls ? end(state, false) : push(state));
            const unquotedBoundary = isDelimiter ? delimit : space;
            return items.reduce((state, text, index) => {
                const next = index === 0 ? state : (quoted ? quotedBoundary : unquotedBoundary)(state);
                const item = { text, quoted, split, glob, secret };
                const add = () => (keepsNulls || text !== '' ? append(next, item) : next);
                return quoted ? add() : write(next, item, false, isDelimiter);
            }, from);
        };
        const result = tokens.reduce(
            ({ splitting, empty, listed }, token, index) => {
                const isList = 'items' in token && token.quoted;
                const isEmpty = isList && token.items.length === 1 && token.items[0] === '';
                const opens = 'split' in token && token.split;
                const isDelimiter = opens && listed && !dialect.supports('listSpaces');
                const read = (segment: Segment) => ('text' in segment ? write(splitting, segment, index === tokens.length - 1 && isClosing, isDelimiter) : append(splitting, segment));
                const isLost = empty && isEmpty && !dialect.supports('adjacentNulls');
                const readList = (items: Items) => (isLost ? append(splitting, { origins: HashSet.make(Origin.Bytes()), certain: true, isMultiple: false }) : list(splitting, items, isDelimiter));
                return { splitting: 'items' in token ? readList(token) : read(token), empty: isEmpty || (empty && 'text' in token && token.text === ''), listed: isList && token.spread ? token.items.length > 0 : listed && !opens };
            },
            { splitting: start, empty: false, listed: false },
        );
        const { edge, exact, certain, current } = result.splitting;
        const isOpen = edge === 'Field';
        const fields = isOpen || (result.listed && !dialect.supports('listNulls')) ? Chunk.append(result.splitting.fields, current) : result.splitting.fields;
        const isNull = Chunk.isEmpty(fields) && tokens.every((token) => 'text' in token && token.text === '') && tokens.some((token) => 'text' in token && token.quoted);
        return { fields: isNull ? [[]] : Chunk.toReadonlyArray(fields).map(Chunk.toReadonlyArray), exact: exact && (!isOpen || certain) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARIES]

const start: Splitting = { fields: Chunk.empty(), current: Chunk.empty(), certain: false, edge: 'Start', exact: true };
const isMany = (segment: Segment) => 'isMultiple' in segment && segment.isMultiple;
const append = ({ fields, current, exact, certain }: Splitting, segment: Segment): Splitting => {
    const multiple = isMany(segment);
    const segments = Chunk.append(current, segment);
    const parted = multiple ? Chunk.isNonEmpty(current) : Option.exists(Chunk.last(current), isMany);
    return { fields: parted ? Chunk.append(fields, multiple ? segments : current) : fields, current: parted && multiple ? Chunk.of(segment) : segments, certain: 'text' in segment || segment.certain || (certain && !parted), edge: 'Field', exact: exact && !multiple };
};
const end = (splitting: Splitting, space: boolean, nulls = true): Splitting => {
    const { fields, current, edge, exact, certain } = splitting;
    const next = space && edge !== 'Closed' && edge !== 'Delimiter' ? 'Separated' : edge;
    const closed = nulls || Chunk.isNonEmpty(current) ? Chunk.append(fields, current) : fields;
    return edge === 'Field' ? { ...start, fields: closed, edge: space ? 'Closed' : 'Start', exact: exact && certain } : { ...splitting, edge: space ? next : 'Start' };
};
const push = ({ fields, current, exact }: Splitting): Splitting => ({ ...start, fields: Chunk.append(fields, current), exact });
const delimit = (splitting: Splitting): Splitting => ({ ...(splitting.edge === 'Closed' ? splitting : push(splitting)), edge: 'Delimiter' });

// --- [WORDS]

const isEmptyQuote = (part: WordPart) => (part.type === 'SglQuoted' && !part.dollar && part.value === '') || (part.type === 'DblQuoted' && part.parts.length === 0);
const endsInList = (part: WordPart): boolean => (part.type === 'ParamExp' && part.param?.value === '@') || (part.type === 'DblQuoted' && Option.exists(Array.last(part.parts), endsInList));
const separatorsOf = (by: string, isZsh: boolean) => {
    const [spaces, delimiters] = Array.partition(
        by,
        Filter.fromPredicate((character) => ' \t\n'.includes(character) && !(isZsh && by.includes(character.repeat(2)))),
    );
    const white = spaces.map(RegExp.escape).join('');
    const other = delimiters.map(RegExp.escape).join('');
    return { space: `[${white}]`, delimiter: `[${other}]`, runs: () => new RegExp(`(?<space>[${white}]+)|[${other}]|(?<text>[^${white}${other}]+)`, 'gv') };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FieldSplitting };
