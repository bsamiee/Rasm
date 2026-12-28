import { Array, Chunk, Data, Filter, HashSet, Iterable, Option, Predicate, Struct } from 'effect';
import type { WordPart } from 'sh-syntax';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

type Token = Data.TaggedEnum<{
    Text: { readonly text: string; readonly quoted: boolean; readonly split: boolean; readonly glob: boolean; readonly secret: boolean };
    Unknown: { readonly origins: HashSet.HashSet<Origin>; readonly certain: boolean; readonly isMultiple: boolean };
    Items: { readonly items: readonly string[]; readonly spread: boolean };
    Break: object;
}>;
const Token = Data.taggedEnum<Token>();

type Segment = Data.TaggedEnum.Value<Token, 'Text' | 'Unknown'>;
type Draft = { readonly segments: Chunk.Chunk<Segment>; readonly certain: boolean };
type Splitting = { readonly fields: Chunk.Chunk<Draft>; readonly current: Draft; readonly edge: 'Field' | 'Start' | 'Closed' | 'Separated' | 'Delimiter'; readonly exact: boolean };
type Reading = { readonly splitting: Splitting; readonly previous: { readonly empty: boolean; readonly list: boolean; readonly delimiter: boolean; readonly break: boolean } };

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

    expand(tokens: readonly Token[], parts: readonly WordPart[]): { readonly fields: readonly (readonly Segment[])[]; readonly exact: boolean } {
        const { dialect, separators } = this.#scope;
        const isClosing = Option.exists(Array.last(parts), isEmptyQuote) && !Option.exists(Array.findLast(parts, Predicate.not(isEmptyQuote)), endsInList);
        const space = (splitting: Splitting) => end(splitting, true, dialect.supports('leadingNulls'));
        const hasSplits = tokens.some((token) => token._tag === 'Text' && token.split);
        const runs = hasSplits ? Option.map(separators, (by) => separatorsOf(by, dialect.isZsh).runs) : Option.none();
        const scan = (from: Splitting, token: Data.TaggedEnum.Value<Token, 'Text'>, pattern: RegExp, isDelimiter: boolean): Splitting => {
            const initial = dialect.isZsh && from.edge === 'Closed' ? { ...from, edge: 'Separated' as const } : from;
            const after = token.text.matchAll(pattern).reduce((splitting, { 0: text, groups }) => {
                const separate = () => (isDelimiter ? Iterable.reduce(text, splitting, delimit) : space(splitting));
                const boundary = () => (groups?.['space'] === undefined ? delimit(splitting) : separate());
                return groups?.['text'] === undefined ? boundary() : append(splitting, { ...token, text });
            }, initial);
            return dialect.isZsh && after.edge === 'Delimiter' ? { ...after, current: { ...blank, certain: true }, edge: 'Field' } : after;
        };
        const write = (splitting: Splitting, token: Data.TaggedEnum.Value<Token, 'Text'>, literal: boolean, isDelimiter: boolean): Splitting => {
            const trailing = literal ? 'nulls' : 'expandedNulls';
            const holdsNull = token.quoted && !token.split && dialect.supports(splitting.edge === 'Field' || splitting.edge === 'Start' ? 'leadingNulls' : trailing);
            const empty: Splitting = holdsNull ? { ...splitting, current: { ...splitting.current, certain: true }, edge: 'Field' } : splitting;
            const nonEmpty = () =>
                token.split ? Option.match(runs, { onNone: () => append(splitting, Token.Unknown({ origins: HashSet.make(Origin.Variable({ name: 'IFS', origins: HashSet.empty() })), certain: false, isMultiple: true })), onSome: (pattern) => scan(splitting, token, pattern, isDelimiter) }) : append(splitting, token);
            return token.text === '' ? empty : nonEmpty();
        };
        const list = (from: Splitting, items: readonly string[], spread: boolean): Splitting => {
            const keepsNulls = !spread || dialect.supports('listNulls');
            return items.reduce((splitting, text, index) => {
                const afterBoundary = () => (keepsNulls ? end(splitting, false) : push(splitting));
                const next = index === 0 ? splitting : afterBoundary();
                return keepsNulls || text !== '' ? append(next, Token.Text({ text, quoted: true, split: false, glob: false, secret: false })) : next;
            }, from);
        };
        const { splitting, previous } = tokens.reduce<Reading>((reading, token, index) => {
            const isEmpty = token._tag === 'Items' && token.items.length === 1 && token.items[0] === '';
            const isSplit = token._tag === 'Break' || (token._tag === 'Text' && token.split);
            const isOpening = isSplit && token._tag === 'Text' && !reading.previous.break;
            const isDelimiter = isSplit && (isOpening ? reading.previous.list && !dialect.supports('listSpaces') : reading.previous.delimiter);
            const isLiteral = index === tokens.length - 1 && isClosing;
            const read = Token.$match({ Unknown: (segment) => append(reading.splitting, segment), Text: (text) => write(reading.splitting, text, isLiteral, isDelimiter), Break: () => (isDelimiter ? delimit : space)(reading.splitting), Items: ({ items, spread }) => list(reading.splitting, items, spread) });
            const isLost = reading.previous.empty && isEmpty && !dialect.supports('adjacentNulls');
            return {
                splitting: isLost ? append(reading.splitting, Token.Unknown({ origins: HashSet.make(Origin.Bytes()), certain: true, isMultiple: false })) : read(token),
                previous: { empty: isEmpty || (reading.previous.empty && token._tag === 'Text' && token.text === ''), list: token._tag === 'Items' && token.spread ? token.items.length > 0 : reading.previous.list && !isOpening, delimiter: isDelimiter, break: token._tag === 'Break' },
            };
        }, start);
        const isOpen = splitting.edge === 'Field';
        const fields = isOpen || (previous.list && !dialect.supports('listNulls')) ? Chunk.append(splitting.fields, splitting.current) : splitting.fields;
        const isNull = Chunk.isEmpty(fields) && tokens.every((token) => token._tag === 'Text' && token.text === '') && tokens.some((token) => token._tag === 'Text' && token.quoted);
        return { fields: isNull ? [[]] : Chunk.toReadonlyArray(fields).map(({ segments }) => Chunk.toReadonlyArray(segments)), exact: splitting.exact && (!isOpen || splitting.current.certain) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARIES]

const blank: Draft = { segments: Chunk.empty(), certain: false };
const start: Reading = { splitting: { fields: Chunk.empty(), current: blank, edge: 'Start', exact: true }, previous: { empty: false, list: false, delimiter: false, break: false } };
const isMany = (segment: Segment) => segment._tag === 'Unknown' && segment.isMultiple;
const append = ({ fields, current, exact }: Splitting, segment: Segment): Splitting => {
    const isMultiple = isMany(segment);
    const segments = Chunk.append(current.segments, segment);
    const isParted = isMultiple ? Chunk.isNonEmpty(current.segments) : Option.exists(Chunk.last(current.segments), isMany);
    return {
        fields: isParted ? Chunk.append(fields, isMultiple ? { segments, certain: true } : current) : fields,
        current: { segments: isParted && isMultiple ? Chunk.of(segment) : segments, certain: segment._tag === 'Text' || segment.certain || (current.certain && !isParted) },
        edge: 'Field',
        exact: exact && !isMultiple,
    };
};
const end = (splitting: Splitting, space: boolean, nulls = true): Splitting => {
    const { fields, current, edge, exact } = splitting;
    const next = space && edge !== 'Closed' && edge !== 'Delimiter' ? 'Separated' : edge;
    const closed = nulls || Chunk.isNonEmpty(current.segments) ? Chunk.append(fields, current) : fields;
    return edge === 'Field' ? { fields: closed, current: blank, edge: space ? 'Closed' : 'Start', exact: exact && current.certain } : { ...splitting, edge: space ? next : 'Start' };
};
const push = (splitting: Splitting): Splitting => ({ ...splitting, fields: Chunk.append(splitting.fields, { ...splitting.current, certain: true }), current: blank, edge: 'Start' });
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
    return { space: `[${white}]`, delimiter: `[${other}]`, runs: new RegExp(`(?<space>[${white}]+)|[${other}]|(?<text>[^${white}${other}]+)`, 'gv') };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FieldSplitting };
