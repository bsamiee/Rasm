import { Array, Match, Option } from 'effect';
import type { BraceExp, Word, WordPart } from 'sh-syntax';
import type { Expansion } from '#/evaluation/expansion';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const integral = /^[+\-]?\d+$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Alternatives = Option.Option<readonly (readonly WordPart[])[]>;
type Reader = Pick<Parameters<typeof Expansion.of>[1], 'scope' | 'split'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandBraces = (word: Word, reader: Reader, braced: Option.Option<Word>): Alternatives => {
    const { dialect } = reader.scope;
    const isPlain = Option.isNone(braced) && !dialect.options.braceccl && dialect.quotesExpandingBraces(word.parts).length === 0;
    return isPlain ? Option.some([word.parts]) : alternate(Option.getOrElse(braced, () => word).parts, reader);
};

const alternate = (parts: readonly WordPart[], reader: Reader, expand = choose): Option.Option<readonly WordPart[][]> =>
    Option.map(
        Option.flatMap(Option.all(parts.values().map((part) => expand(part, reader))), multiply(reader)),
        Array.map((selection) => selection.flat()),
    );

const multiply =
    ({ scope }: Reader) =>
    <A>(lists: readonly (readonly A[])[]): Option.Option<readonly (readonly A[])[]> =>
        lists.reduce((size, { length }) => size * length, 1) <= scope.limits.maxBraceWords ? Option.some(lists.reduce<readonly (readonly A[])[]>((heads, tails) => Array.cartesianWith(heads, tails, (head, tail): readonly A[] => Array.append(head, tail)), [[]])) : Option.none();

const choose: (part: WordPart, reader: Reader) => Alternatives = Match.fn((part: WordPart, _reader: Reader) => part).pipe(
    Match.withReturnType<Alternatives>(),
    Match.when({ type: 'BraceExp' }, (brace, _, reader) => (brace.sequence ? sequence(brace, reader) : Option.map(Option.all(brace.elems.values().map(({ parts }) => alternate(parts, reader))), Array.flatten))),
    Match.when({ type: 'DblQuoted' }, (quoted, _, reader) => {
        const split = reader.scope.dialect.quotesExpandingBraces([quoted]).filter((quote) => Option.isSome(reader.split(quote.quoted)));
        const isOpaque = split.some((quote) => quote.parent === 'CmdSubst' || quote.quoted.parts.some((inner) => inner.type === 'Lit' && inner.value.includes("'")));
        return isOpaque
            ? Option.none()
            : Array.match(split, {
                  onEmpty: () => Option.some([[quoted]]),
                  onNonEmpty: () =>
                      Option.map(
                          alternate(quoted.parts, reader, unfold),
                          Array.map((parts) => [{ ...quoted, parts }]),
                      ),
              });
    }),
    Match.orElse((plain, _, reader) => (plain.type === 'Lit' && reader.scope.dialect.options.braceccl && /\{[^,\{\}]+\}/v.test(plain.value) ? Option.none() : Option.some([[plain]]))),
);

const unfold: typeof choose = Match.fn((part: WordPart, _reader: Reader) => part).pipe(
    Match.withReturnType<Alternatives>(),
    Match.when({ type: 'DblQuoted' }, (quoted, _, reader) =>
        Option.match(reader.split(quoted), {
            onNone: () => Option.some([[quoted]]),
            onSome: (braced) =>
                Option.map(
                    alternate(braced.parts, reader),
                    Array.map((parts) => [{ ...quoted, parts }]),
                ),
        }),
    ),
    Match.when({ type: 'ParamExp' }, (exp, _, reader) => {
        const alternatives = (word: Word | null = null): Option.Option<readonly (Word | null)[]> =>
            word === null
                ? Option.some([null])
                : Option.map(
                      alternate(word.parts, reader, unfold),
                      Array.map((parts) => ({ ...word, parts })),
                  );
        const words = Option.flatMap(Option.all([alternatives(exp.exp?.word), alternatives(exp.repl?.orig), alternatives(exp.repl?.with)]), multiply(reader));
        return Option.map(
            words,
            Array.map(([word = null, orig = null, replaced = null]) => [{ ...exp, exp: exp.exp && { ...exp.exp, word }, repl: exp.repl && { ...exp.repl, orig, with: replaced } }]),
        );
    }),
    Match.orElse((plain) => Option.some([[plain]])),
);

const sequence = ({ elems, start, end, lbrace, rbrace }: BraceExp, { scope }: Reader): Alternatives => {
    const bounds = Option.all(elems.values().map((word) => Tree.literal(word)));
    const counted = Option.flatMap(bounds, (texts) => count(texts, scope));
    return Option.map(
        counted,
        Array.map((value) => [{ type: 'SglQuoted', start, end, left: lbrace, right: rbrace, dollar: false, value }] as const),
    );
};

const count = (bounds: readonly string[], { dialect, limits }: Reader['scope']): Option.Option<readonly string[]> => {
    const [start = '', end = '', step] = bounds;
    const { isZsh } = dialect;
    const isNumber = (text: string) => integral.test(text) && (!isZsh || !text.startsWith('+'));
    const numeric = isNumber(start) && isNumber(end);
    const letters = (step === undefined || !isZsh) && [start, end].every((text) => (isZsh ? [...text].length === 1 : /^[A-Za-z]$/v.test(text)));
    const stepped = step === undefined || (isNumber(step) && dialect.supports('sequenceIncrement'));
    const padding = (isZsh ? bounds : [start, end]).filter((text) => /^-?0\d/v.test(text));
    const width = dialect.supports('sequencePadding') && padding.length > 0 ? (isZsh ? padding : [start, end]).reduce((longest, word) => Math.max(longest, word.length), 0) : 0;
    const read = numeric ? Number : (text: string) => text.codePointAt(0) ?? 0;
    const digit = (value: number) => (value < 0 ? `-${(-value).toString().padStart(width - 1, '0')}` : value.toString().padStart(width, '0'));
    const write = numeric ? digit : (code: number) => (code === 0x5c && !isZsh ? '' : String.fromCodePoint(code));
    const from = read(start);
    const to = read(end);
    const increment = Number(step ?? 1);
    const gap = increment === 0 ? 1 : Math.abs(increment);
    const total = Math.floor(Math.abs(to - from) / gap) + 1;
    const valid = (size: number) => size <= limits.maxBraceWords && [from, to, increment].every(Number.isSafeInteger) && (!isZsh || increment !== 0);
    const format = (index: number) => write(from + Math.sign(to - from) * (isZsh && increment < 0 ? total - index - 1 : index) * gap);
    return stepped && (numeric || letters) ? Option.map(Option.liftPredicate(total, valid), (size) => Array.makeBy(size, format)) : Option.some([`{${bounds.join('..')}}`]);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { expandBraces };
