import { Array, Match, Option, Struct, UndefinedOr } from 'effect';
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
    const scales = [
        { fits: integral.test(start) && integral.test(end), read: Number, write: (value: number) => (value < 0 ? `-${`${-value}`.padStart(Math.max(width - 1, 0), '0')}` : `${value}`.padStart(width, '0')) },
        { fits: [...start].length === 1 && [...end].length === 1 && (step === undefined || !dialect.isZsh), read: (text: string) => text.codePointAt(0) ?? 0, write: (code: number) => (code === 0x5c && !dialect.isZsh ? '' : String.fromCodePoint(code)) },
    ];
    const stride = UndefinedOr.match(step, { onUndefined: () => Option.some(1), onDefined: (given) => (integral.test(given) && dialect.supports('sequenceIncrement') ? Option.some(Number(given)) : Option.none()) });
    return Array.findFirst(scales, Struct.get('fits')).pipe(
        Option.product(stride),
        Option.match({
            onNone: () => Option.some([`{${[start, end, ...Array.fromNullishOr(step)].join('..')}}`]),
            onSome: ([{ read, write }, by]) => {
                const from = read(start);
                const to = read(end);
                const gap = Math.abs(by) || 1;
                const total = Math.floor(Math.abs(to - from) / gap) + 1;
                const values = Option.map(
                    Option.liftPredicate(total, (held) => held <= MAX_BRACE_WORDS && [from, to, by].every(Number.isSafeInteger)),
                    (held) => Array.makeBy(held, (index) => write(from + Math.sign(to - from || 1) * index * gap)),
                );
                return dialect.isZsh && by < 0 ? Option.map(values, Array.reverse) : values;
            },
        }),
    );
};
const sequence = ({ elems, start, end, lbrace, rbrace }: BraceExp, dialect: Dialect): Alternatives => {
    const bounds = Option.all(elems.map(({ parts: [part, ...others] }) => (part?.type === 'Lit' && others.length === 0 ? Option.some(part.value) : Option.none())));
    const counted = Option.flatMap(bounds, (held) => (dialect.isZsh && held[2] === '0' && dialect.supports('sequenceIncrement') ? Option.none() : count(held, dialect)));
    return Option.map(
        counted,
        Array.map((value) => [{ type: 'SglQuoted', start, end, left: lbrace, right: rbrace, dollar: false, value }] as const),
    );
};

// --- [ALTERNATIVES]

const choose = (part: WordPart, reader: Reader): Alternatives =>
    Match.value(part).pipe(
        Match.when({ type: 'BraceExp' }, (brace) => (brace.sequence ? sequence(brace, reader.dialect) : Option.map(Option.all(brace.elems.map(({ parts }) => alternate(parts, reader, choose))), Array.flatten))),
        Match.when({ type: 'Lit', value: (value: string) => reader.dialect.options.braceccl && /\{[^,\{\}]+\}/v.test(value) }, () => Option.none()),
        Match.when({ type: 'DblQuoted' }, (quoted) => {
            const split = reader.dialect.quotesExpandingBraces([quoted]).filter((found) => Option.isSome(reader.split(found.quoted)));
            const isOpaque = split.some((found) => found.parent === 'CmdSubst' || found.quoted.parts.some((inner) => inner.type === 'Lit' && inner.value.includes("'")));
            const parts = Array.isReadonlyArrayEmpty(split) ? Option.some([quoted.parts]) : alternate(quoted.parts, reader, unfold);
            return isOpaque
                ? Option.none()
                : Option.map(
                      parts,
                      Array.map((held) => [{ ...quoted, parts: [...held] }]),
                  );
        }),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const unfold = (part: WordPart, reader: Reader): Alternatives =>
    Match.value(part).pipe(
        Match.when({ type: 'DblQuoted' }, (quoted) =>
            Option.match(reader.split(quoted), {
                onNone: () => Option.some([[quoted]]),
                onSome: ({ parts }) =>
                    Option.map(
                        alternate(parts, reader, choose),
                        Array.map((held) => [{ ...quoted, parts: [...held] }]),
                    ),
            }),
        ),
        Match.when({ type: 'ParamExp' }, (exp) => {
            const words = Option.all(
                [exp.exp?.word, exp.repl?.orig, exp.repl?.with].map((word) =>
                    UndefinedOr.match(word ?? undefined, {
                        onUndefined: () => Option.some([null]),
                        onDefined: (held) =>
                            Option.map(
                                alternate(held.parts, reader, unfold),
                                Array.map((parts): Word | null => ({ ...held, parts: [...parts] })),
                            ),
                    }),
                ),
            );
            return Option.map(
                Option.flatMap(words, multiply),
                Array.map(([word = null, orig = null, replaced = null]) => [{ ...exp, exp: exp.exp && { ...exp.exp, word }, repl: exp.repl && { ...exp.repl, orig, with: replaced } }]),
            );
        }),
        Match.orElse((plain) => Option.some([[plain]])),
    );
const multiply = <A>(lists: readonly (readonly A[])[]): Option.Option<readonly (readonly A[])[]> =>
    lists.reduce((size, { length }) => size * length, 1) <= MAX_BRACE_WORDS ? Option.some(lists.reduce<readonly (readonly A[])[]>((heads, tails) => Array.cartesianWith(heads, tails, (head, tail): readonly A[] => Array.append(head, tail)), [[]])) : Option.none();
const alternate = (parts: readonly WordPart[], reader: Reader, pick: typeof choose): Alternatives => Option.flatMap(Option.all(parts.map((part) => pick(part, reader))), multiply).pipe(Option.map(Array.map(Array.flatten)));

const expandBraces = (word: Word, reader: Reader): Alternatives => {
    const { dialect, split } = reader;
    const braced = split(word);
    const isPlain = Option.isNone(braced) && !dialect.options.braceccl && dialect.quotesExpandingBraces(word.parts).length === 0;
    return isPlain ? Option.some([word.parts]) : alternate(Option.getOrElse(braced, () => word).parts, reader, choose);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { expandBraces };
