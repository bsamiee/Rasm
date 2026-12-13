import { mathFunctionNames } from '@csstools/css-calc';
import { type ColorData, color, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, isCommentNode, isFunctionNode, isSimpleBlockNode, isTokenNode, isWhiteSpaceOrCommentNode, parseListOfComponentValues, type SimpleBlockNode, sourceIndices, type TokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenColon, isTokenComma, isTokenDelim, isTokenDimension, isTokenIdent, isTokenSemicolon, tokenize, TokenType } from '@csstools/css-tokenizer';
import { isMediaConditionList, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Filter, Match, Option, Predicate, Record } from 'effect';
import { type AtRule, Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly start: number; readonly end: number };
type Visit<A> = { readonly emit?: readonly A[]; readonly recurse?: boolean };
type Read = { readonly name: string; readonly span: Span };
type ReadOptions = { readonly rangeOnly: boolean; readonly guarded: boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHITESPACE = /\s+/gu;
const RANGE_DELIMS = new Set(['<', '>']);
const SKIP = { recurse: false } as const;
const DELIMITERS = { comma: isTokenComma, semicolon: isTokenSemicolon } as const;
const COLOR_KINDS = {
    combinator: new Set([SyntaxFlag.ColorMix, SyntaxFlag.ColorMixVariadic, SyntaxFlag.ContrastColor]),
    relative: new Set([SyntaxFlag.RelativeColorSyntax, SyntaxFlag.RelativeAlphaSyntax]),
    hex: new Set([SyntaxFlag.Hex]),
    named: new Set([SyntaxFlag.NamedColor]),
    keyword: new Set([SyntaxFlag.ColorKeyword]),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const memo = <K extends object, A>(stamp: (key: K) => string, compute: (key: K) => A): ((key: K) => A) => {
    const entries = new WeakMap<K, { readonly stamp: string; readonly value: A }>();
    return (key) => {
        const current = stamp(key);
        return Option.fromUndefinedOr(entries.get(key)).pipe(
            Option.filter((entry) => entry.stamp === current),
            Option.getOrElse(() => {
                const entry = { stamp: current, value: compute(key) };
                entries.set(key, entry);
                return entry;
            }),
        ).value;
    };
};

const source = (node: Declaration | AtRule): string => {
    const [text, raw] = node instanceof Declaration ? [node.value, node.raws.value] : [node.params, node.raws.params];
    return raw !== undefined && raw.value === text ? raw.raw : text;
};

const rawPart = (raws: unknown, key: 'between' | 'prefix' | 'raw' | 'suffix', fallback = ''): string => (Predicate.isObject(raws) && key in raws && Predicate.isString(raws[key]) && raws[key].length > 0 ? raws[key] : fallback);

const offset = (node: Declaration | AtRule): number =>
    node instanceof Declaration
        ? [rawPart(node.raws['prop'], 'prefix'), rawPart(node.raws['prop'], 'raw', node.prop), rawPart(node.raws['prop'], 'suffix'), rawPart(node.raws, 'between', ':'), rawPart(node.raws.value, 'prefix')].join('').length
        : 1 + node.name.length + (node.raws.afterName?.length ?? 0);

const parse = (css: string): readonly ComponentValue[] => parseListOfComponentValues(tokenize({ css }));

const of = memo(source, (node: Declaration | AtRule) => parse(source(node)));

const span = (node: { tokens: () => CSSToken[] }): Span => {
    const [start, end] = sourceIndices(node);
    return { start, end: end + 1 };
};

const match = <A>(node: ComponentValue, { onFunction, onBlock, onToken, onOther }: { readonly onFunction?: (fn: FunctionNode) => A; readonly onBlock?: (block: SimpleBlockNode) => A; readonly onToken?: (token: TokenNode) => A; readonly onOther: () => A }): A => {
    const fnStep = isFunctionNode(node) && onFunction !== undefined ? () => onFunction(node) : undefined;
    const blockStep = isSimpleBlockNode(node) && onBlock !== undefined ? () => onBlock(node) : undefined;
    const tokenStep = isTokenNode(node) && onToken !== undefined ? () => onToken(node) : undefined;
    return (fnStep ?? blockStep ?? tokenStep ?? onOther)();
};

const collect = <A>(nodes: readonly ComponentValue[], visit: (node: ComponentValue) => Visit<A>): readonly A[] =>
    nodes.flatMap((node) => {
        const { emit = [], recurse = true } = visit(node);
        return [...emit, ...(recurse && (isFunctionNode(node) || isSimpleBlockNode(node)) ? collect(node.value, visit) : [])];
    });

const isCall =
    (name: string) =>
    (node: ComponentValue): node is FunctionNode =>
        isFunctionNode(node) && node.getName().toLowerCase() === name;

const ident = (node: ComponentValue): Option.Option<string> => (isTokenNode(node) && isTokenIdent(node.value) ? Option.some(node.value[4].value.toLowerCase()) : Option.none());

const dashed = (node: ComponentValue): Option.Option<Read> => (isTokenNode(node) && isTokenIdent(node.value) && node.value[4].value.startsWith('--') ? Option.some({ name: node.value[4].value, span: span(node) }) : Option.none());

const isColon = (node: ComponentValue): boolean => isTokenNode(node) && isTokenColon(node.value);

const isRangeDelim = (node: ComponentValue): boolean => isTokenNode(node) && isTokenDelim(node.value) && RANGE_DELIMS.has(node.value[4].value);

const split = (nodes: readonly ComponentValue[], by: keyof typeof DELIMITERS): readonly (readonly ComponentValue[])[] => {
    const cuts = nodes.flatMap((node, index) => (isTokenNode(node) && DELIMITERS[by](node.value) ? [index] : []));
    return Array.match(nodes, { onEmpty: Array.empty, onNonEmpty: () => Array.zip([-1, ...cuts], [...cuts, nodes.length]).map(([from, to]) => nodes.slice(from + 1, to)) });
};

const args = (fn: FunctionNode): readonly (readonly ComponentValue[])[] => split(fn.value, 'comma');

const handle = (fn: FunctionNode, options: ReadOptions): Visit<Read> => READ_HANDLERS[fn.getName().toLowerCase()]?.(fn, options) ?? {};

const varReads = (nodes: readonly ComponentValue[], options: ReadOptions): readonly Read[] => collect(nodes, (node) => (isFunctionNode(node) ? handle(node, { ...options, rangeOnly: false }) : {}));

const varFunctionReads = (fn: FunctionNode, options: ReadOptions): readonly Read[] => {
    const [first = [], ...fallbacks] = args(fn);
    return [...(options.guarded || fallbacks.length === 0 ? Array.getSomes(first.map(dashed)) : []), ...fallbacks.flatMap((branch) => varReads(branch, options))];
};

const segmentReads = (segment: readonly ComponentValue[], options: ReadOptions): readonly Read[] =>
    collect(segment, (node) => (isFunctionNode(node) ? handle(node, options) : Option.match(dashed(node), { onNone: () => ({}), onSome: (read) => ({ emit: [read], recurse: false }) })));

const styleQueryReads = (nodes: readonly ComponentValue[], options: ReadOptions): readonly Read[] =>
    Array.findFirstIndex(nodes, isColon).pipe(
        Option.match({
            onSome: (index) => (options.rangeOnly ? [] : [...segmentReads(nodes.slice(0, index), options), ...varReads(nodes.slice(index + 1), options)]),
            onNone: () =>
                nodes.some(isRangeDelim)
                    ? segmentReads(nodes, options)
                    : nodes.flatMap((node) =>
                          match<readonly Read[]>(node, {
                              onBlock: (block) => styleQueryReads(block.value, options),
                              onFunction: (fn) => (options.rangeOnly ? [] : varReads([fn], options)),
                              onToken: (token) => (options.rangeOnly ? [] : Option.toArray(dashed(token))),
                              onOther: () => [],
                          }),
                      ),
        }),
    );

const READ_HANDLERS: Record.ReadonlyRecord<string, (fn: FunctionNode, options: ReadOptions) => Visit<Read>> = {
    url: () => SKIP,
    var: (fn, options) => ({ emit: varFunctionReads(fn, options), recurse: false }),
    style: (fn, options) => ({ emit: styleQueryReads(fn.value, options), recurse: false }),
};

const READ_KINDS = {
    var: handle,
    style: (fn: FunctionNode, options: ReadOptions): Visit<Read> => (isCall('style')(fn) ? handle(fn, options) : {}),
} as const;

const parenTokens = (fn: FunctionNode): CSSToken[] => [[TokenType.OpenParen, '(', fn.name[3], fn.name[3], undefined], ...fn.value.flatMap((part) => part.tokens()), [TokenType.CloseParen, ')', fn.endToken[2], fn.endToken[3], undefined]];

const mediaFeatures: (node: unknown) => readonly MediaFeature[] = Match.type<unknown>().pipe(
    Match.when(isMediaFeature, (feature) => [feature]),
    Match.when(isMediaConditionList, (list) => [...mediaFeatures(list.leading), ...list.list.flatMap((item) => mediaFeatures(item.media))]),
    Match.when(
        (item: unknown): item is { readonly media: unknown } => Predicate.isObject(item) && 'media' in item && item['media'] !== undefined,
        ({ media }) => mediaFeatures(media),
    ),
    Match.orElse(Array.empty<MediaFeature>),
);

const features = (queries: readonly MediaQuery[]): readonly MediaFeature[] => queries.flatMap((query) => (isMediaQueryInvalid(query) ? [] : mediaFeatures(query)));

const lexer = (result: PostcssResult): Option.Option<Lexer> => Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => Predicate.isObject(value) && 'matchType' in value && Predicate.isFunction(value['matchType']));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Value = {
    memo,
    parse,
    of,
    offset,
    span,
    at: (node: Declaration | AtRule, { start, end }: Span): Span => {
        const base = offset(node);
        return { start: base + start, end: base + end };
    },
    collect,
    match,
    significant: (nodes: readonly ComponentValue[]): readonly ComponentValue[] => nodes.filter((node) => !isWhiteSpaceOrCommentNode(node)),
    isCall,
    ident,
    idents: memo(source, (node: Declaration | AtRule): ReadonlySet<string> => new Set(Array.getSomes(of(node).map(ident)))),
    dashed,
    split,
    args,
    branches: (fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] =>
        Array.filterMap(
            split(fn.value, 'semicolon'),
            Filter.fromPredicateOption((branch) => Array.findFirstIndex(branch, isColon).pipe(Option.map((index) => ({ condition: branch.slice(0, index), value: branch.slice(index + 1) })))),
        ),
    text: (nodes: readonly ComponentValue[]): string =>
        nodes
            .filter((node) => !isCommentNode(node))
            .map((node) => node.toString())
            .join('')
            .replaceAll(WHITESPACE, ' ')
            .trim(),
    reads: (nodes: readonly ComponentValue[], { kind, rangeOnly = false, guarded = false }: { readonly kind: keyof typeof READ_KINDS; readonly rangeOnly?: boolean; readonly guarded?: boolean }): readonly Read[] =>
        collect(nodes, (node) => (isFunctionNode(node) ? READ_KINDS[kind](node, { rangeOnly, guarded }) : {})),
    media: (node: FunctionNode | SimpleBlockNode): readonly MediaFeature[] =>
        isFunctionNode(node)
            ? Option.liftPredicate(features(parseFromTokens(node.value.flatMap((part) => part.tokens()))), Array.isReadonlyArrayNonEmpty).pipe(Option.getOrElse(() => features(parseFromTokens(parenTokens(node)))))
            : features(parseFromTokens(node.tokens())),
    isMath: (fn: FunctionNode): boolean => mathFunctionNames.has(fn.getName().toLowerCase()),
    color: (node: ComponentValue): Option.Option<ColorData> => Option.liftPredicate(color(node), (data): data is ColorData => data !== false),
    colorKind: ({ syntaxFlags }: ColorData) => Array.findFirst(Record.keys(COLOR_KINDS), (kind) => !syntaxFlags.isDisjointFrom(COLOR_KINDS[kind])).pipe(Option.getOrElse(() => 'literal' as const)),
    dimensions: (nodes: readonly ComponentValue[], units: ReadonlySet<string>): readonly { readonly unit: string; readonly span: Span }[] =>
        collect(nodes, (node) =>
            match<Visit<{ readonly unit: string; readonly span: Span }>>(node, {
                onFunction: (fn) => (isCall('url')(fn) ? SKIP : {}),
                onToken: (token) => (isTokenDimension(token.value) && units.has(token.value[4].unit.toLowerCase()) ? { emit: [{ unit: token.value[4].unit.toLowerCase(), span: span(token) }], recurse: false } : {}),
                onOther: () => ({}),
            }),
        ),
    lexer,
    matches: (result: PostcssResult, type: string, nodes: readonly ComponentValue[]): boolean =>
        Option.exists(lexer(result), (entry) => entry.matchType(type, nodes.map((node) => node.toString()).join('')).error === null),
    fix: (node: Declaration | AtRule, { start, end }: Span, replacement: string): (() => void) => {
        const initial = source(node).length;
        return () => {
            const current = source(node);
            const shift = current.length - initial;
            const next = `${current.slice(0, start + shift)}${replacement}${current.slice(end + shift)}`;
            node.assign(node instanceof Declaration ? { value: next } : { params: next });
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Value };
