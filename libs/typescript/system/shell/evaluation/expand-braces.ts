import { Array, Match, Number, Option } from 'effect';
import type { BraceExp, DblQuoted, Word, WordPart } from 'sh-syntax';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_BRACE_WORDS = 10_000;
const integral = /^[+\-]?\d+$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Alternatives = Option.Option<readonly (readonly WordPart[])[]>;
type Reader = { readonly dialect: Dialect; readonly split: (node: Word | DblQuoted) => Option.Option<Word> };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEQUENCES]

const count = ([start = '', end = '', step]: readonly string[], dialect: Dialect): Option.Option<readonly string[]> => {
    const width = dialect.supports('sequencePadding') && [start, end].some((text) => /^[+\-]?0\d/v.test(text)) ? Math.max(start.length, end.length) : 0;
    const digits = { read: Number.Number, write: (value: number) => (value < 0 ? `-${`${-value}`.padStart(Math.max(width - 1, 0), '0')}` : `${value}`.padStart(width, '0')) };
    const letters = { read: (text: string) => text.codePointAt(0) ?? 0, write: (code: number) => (code === 0x5c && !dialect.isZsh ? '' : String.fromCodePoint(code)) };
    const isDigits = integral.test(start) && integral.test(end);
    const isLetters = [...start].length === 1 && [...end].length === 1 && (step === undefined || !dialect.isZsh);
    const isStepped = step === undefined || (integral.test(step) && dialect.supports('sequenceIncrement'));
    const { read, write } = isDigits ? digits : letters;
    const from = read(start);
    const to = read(end);
    const increment = Number.Number(step ?? 1);
    const gap = Math.abs(increment) || 1;
    const total = Math.floor(Math.abs(to - from) / gap) + 1;
    const isBounded = total <= MAX_BRACE_WORDS && [from, to, increment].every(Number.Number.isSafeInteger);
    const values = isBounded ? Option.some(Array.makeBy(total, (index) => write(from + Math.sign(to - from || 1) * index * gap))) : Option.none();
    const literal = `{${[start, end, ...Array.fromNullishOr(step)].join('..')}}`;
    const ordered = dialect.isZsh && increment < 0 ? Option.map(values, Array.reverse) : values;
    return isStepped && (isDigits || isLetters) ? ordered : Option.some([literal]);
};
const sequence = ({ elems, start, end, lbrace, rbrace }: BraceExp, dialect: Dialect): Alternatives => {
    const bounds = Option.all(elems.map(({ parts: [part, ...others] }) => (part?.type === 'Lit' && others.length === 0 ? Option.some(part.value) : Option.none())));
    const counted = Option.flatMap(bounds, (texts) => (dialect.isZsh && texts[2] === '0' && dialect.supports('sequenceIncrement') ? Option.none() : count(texts, dialect)));
    return Option.map(
        counted,
        Array.map((value) => [{ type: 'SglQuoted', start, end, left: lbrace, right: rbrace, dollar: false, value }] as const),
    );
};

// --- [ALTERNATIVES]

const multiply = <A>(lists: readonly (readonly A[])[]): Option.Option<readonly (readonly A[])[]> =>
    lists.reduce((size, { length }) => size * length, 1) <= MAX_BRACE_WORDS ? Option.some(lists.reduce<readonly (readonly A[])[]>((heads, tails) => Array.cartesianWith(heads, tails, (head, tail): readonly A[] => Array.append(head, tail)), [[]])) : Option.none();
const alternate = <A = readonly WordPart[]>(parts: readonly WordPart[], reader: Reader, isQuoted: boolean, make: (parts: WordPart[]) => A): Option.Option<readonly A[]> =>
    Option.map(
        Option.flatMap(Option.all(parts.map((part) => (isQuoted ? unfold : choose)(part, reader))), multiply),
        Array.map((chosen) => make(chosen.flat())),
    );
const choose = (part: WordPart, reader: Reader): Alternatives =>
    Match.value(part).pipe(
        Match.withReturnType<Alternatives>(),
        Match.when({ type: 'BraceExp' }, (brace) => (brace.sequence ? sequence(brace, reader.dialect) : Option.map(Option.all(brace.elems.map(({ parts }) => alternate(parts, reader, false, (chosen): readonly WordPart[] => chosen))), Array.flatten))),
        Match.when({ type: 'Lit', value: (value: string) => reader.dialect.options.braceccl && /\{[^,\{\}]+\}/v.test(value) }, () => Option.none()),
        Match.when({ type: 'DblQuoted' }, (quoted) => {
            const split = reader.dialect.quotesExpandingBraces([quoted]).filter((found) => Option.isSome(reader.split(found.quoted)));
            const isOpaque = split.some((found) => found.parent === 'CmdSubst' || found.quoted.parts.some((inner) => inner.type === 'Lit' && inner.value.includes("'")));
            const alternatives = split.length === 0 ? Option.some([[quoted]]) : alternate(quoted.parts, reader, true, (parts): readonly WordPart[] => [{ ...quoted, parts }]);
            return isOpaque ? Option.none() : alternatives;
        }),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const unfold = (part: WordPart, reader: Reader): Alternatives =>
    Match.value(part).pipe(
        Match.withReturnType<Alternatives>(),
        Match.when({ type: 'DblQuoted' }, (quoted) => Option.match(reader.split(quoted), { onNone: () => Option.some([[quoted]]), onSome: (braced) => alternate(braced.parts, reader, false, (parts): readonly WordPart[] => [{ ...quoted, parts }]) })),
        Match.when({ type: 'ParamExp' }, (exp) => {
            const alternatives = (word: Word | null = null): Option.Option<readonly (Word | null)[]> => (word === null ? Option.some([null]) : alternate(word.parts, reader, true, (parts): Word => ({ ...word, parts })));
            const words = Option.flatMap(Option.all([alternatives(exp.exp?.word), alternatives(exp.repl?.orig), alternatives(exp.repl?.with)]), multiply);
            return Option.map(
                words,
                Array.map(([word = null, orig = null, replaced = null]) => [{ ...exp, exp: exp.exp && { ...exp.exp, word }, repl: exp.repl && { ...exp.repl, orig, with: replaced } }]),
            );
        }),
        Match.orElse((plain) => Option.some([[plain]])),
    );

const expandBraces = (word: Word, reader: Reader): Alternatives => {
    const { dialect, split } = reader;
    const braced = split(word);
    const isPlain = Option.isNone(braced) && !dialect.options.braceccl && dialect.quotesExpandingBraces(word.parts).length === 0;
    return isPlain ? Option.some([word.parts]) : alternate(Option.getOrElse(braced, () => word).parts, reader, false, (parts): readonly WordPart[] => parts);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { expandBraces };
