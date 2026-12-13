import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, parseListOfComponentValues, type SimpleBlockNode, sourceIndices, type TokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenColon, isTokenComma, isTokenDelim, isTokenIdent, isTokenSemicolon, tokenize, TokenType } from '@csstools/css-tokenizer';
import { isMediaConditionList, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Chunk, Filter, Match, Option, Predicate, type Record, Result, Schema } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGEX_STRING = /^\/(?<pattern>.+)\/(?<flags>[a-z]*)$/u;
const RANGE_DELIMS = new Set(['<', '>']);
const declCache = new WeakMap<Declaration, readonly ComponentValue[]>();
const atRuleParamCache = new WeakMap<AtRule, readonly ComponentValue[]>();

// --- [MODELS] --------------------------------------------------------------------------

const PatternStringSchema = Schema.String.check(Schema.makeFilter((value) => Option.match(parseRegexString(value), { onNone: () => true, onSome: Result.isSuccess }), { expected: 'literal string or valid /pattern/flags regular expression' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRegexString = (pattern: string): Option.Option<Result.Result<RegExp, unknown>> => Option.fromNullishOr(REGEX_STRING.exec(pattern)?.groups).pipe(Option.flatMap(({ pattern: body, flags = '' }) => Option.map(Option.fromNullishOr(body), (source) => Result.try(() => new RegExp(source, flags)))));

const readString = (value: unknown, key: string): string => (Predicate.isObject(value) && key in value && Predicate.isString(value[key]) ? value[key] : '');

const parse = (css: string): readonly ComponentValue[] => parseListOfComponentValues(tokenize({ css }));

const parseDecl = (declaration: Declaration): readonly ComponentValue[] => declCache.getOrInsertComputed(declaration, (decl) => parse(decl.value));

const splitByToken = (items: readonly ComponentValue[], isDelim: (token: CSSToken) => boolean): readonly (readonly ComponentValue[])[] => {
    const [groups, tail] = Array.reduce(items, [Chunk.empty<readonly ComponentValue[]>(), Chunk.empty<ComponentValue>()] as const, ([acc, current], item) =>
        isTokenNode(item) && isDelim(item.value) ? ([Chunk.append(acc, Chunk.toReadonlyArray(current)), Chunk.empty<ComponentValue>()] as const) : ([acc, Chunk.append(current, item)] as const),
    );
    return Chunk.append(groups, Chunk.toReadonlyArray(tail)).pipe(Chunk.toReadonlyArray);
};

const splitComma = (items: readonly ComponentValue[]): readonly (readonly ComponentValue[])[] => {
    const nonEmpty = items.some((item) => isTokenNode(item) && isTokenComma(item.value)) ? splitByToken(items, isTokenComma) : [items];
    return items.length === 0 ? [] : nonEmpty;
};

const args = (fn: FunctionNode): readonly (readonly ComponentValue[])[] => splitComma(fn.value);

const span = (node: { tokens: () => CSSToken[] }): { readonly start: number; readonly end: number } => {
    const [start, end] = sourceIndices(node);
    return { start, end: end + 1 };
};

const matchNode = <A>(node: ComponentValue, { onFunction, onBlock, onToken, onOther }: { readonly onFunction?: (fn: FunctionNode) => A; readonly onBlock?: (block: SimpleBlockNode) => A; readonly onToken?: (token: TokenNode) => A; readonly onOther: () => A }): A => {
    const fnStep = isFunctionNode(node) && onFunction !== undefined ? () => onFunction(node) : undefined;
    const blockStep = isSimpleBlockNode(node) && onBlock !== undefined ? () => onBlock(node) : undefined;
    const tokenStep = isTokenNode(node) && onToken !== undefined ? () => onToken(node) : undefined;
    return (fnStep ?? blockStep ?? tokenStep ?? onOther)();
};

const collect = <A>(items: readonly ComponentValue[], visit: (node: ComponentValue) => { readonly emit?: readonly A[]; readonly recurse?: boolean }): readonly A[] =>
    items.flatMap((node) => {
        const decision = visit(node);
        return [...(decision.emit ?? []), ...(decision.recurse !== false && (isFunctionNode(node) || isSimpleBlockNode(node)) ? collect(node.value, visit) : [])];
    });

const isColon = (item: ComponentValue): boolean => isTokenNode(item) && isTokenColon(item.value);

const dashedIdentRef = (node: ComponentValue): Option.Option<{ readonly name: string; readonly start: number; readonly end: number }> => (isTokenNode(node) && isTokenIdent(node.value) && node.value[4].value.startsWith('--') ? Option.some({ name: node.value[4].value, ...span(node) }) : Option.none());

const VAR_FN_HANDLERS: Record.ReadonlyRecord<string, (fn: FunctionNode, options: { readonly rangeOnly: boolean; readonly includeGuarded: boolean }) => { readonly emit?: readonly { readonly name: string; readonly start: number; readonly end: number }[]; readonly recurse?: boolean }> = {
    url: () => ({ recurse: false }),
    var: (fn, { includeGuarded }) => ({ emit: readVarFunction(fn, includeGuarded), recurse: false }),
    style: (fn, options) => ({ emit: styleQueryReads(fn.value, options), recurse: false }),
};

const readVarFunction = (fn: FunctionNode, includeGuarded: boolean): readonly { readonly name: string; readonly start: number; readonly end: number }[] => {
    const [first, ...fallbacks] = args(fn);
    return [...(first !== undefined && (includeGuarded || fallbacks.length === 0) ? Array.filterMap(first, Filter.fromPredicateOption(dashedIdentRef)) : []), ...fallbacks.flatMap((branch) => varReads(branch, { includeGuarded }))];
};

const collectStyleSegment = (segment: readonly ComponentValue[], options: { readonly rangeOnly: boolean; readonly includeGuarded: boolean }): readonly { readonly name: string; readonly start: number; readonly end: number }[] =>
    collect(segment, (node) => (isFunctionNode(node) ? (VAR_FN_HANDLERS[node.getName().toLowerCase()]?.(node, options) ?? {}) : Option.match(dashedIdentRef(node), { onNone: () => ({}), onSome: (ref) => ({ emit: [ref], recurse: false }) })));

const styleQueryReads = (nodes: readonly ComponentValue[], options: { readonly rangeOnly: boolean; readonly includeGuarded: boolean }): readonly { readonly name: string; readonly start: number; readonly end: number }[] =>
    Array.findFirstIndex(nodes, isColon).pipe(
        Option.match({
            onSome: (colonIndex) => (options.rangeOnly ? [] : [...collectStyleSegment(nodes.slice(0, colonIndex), options), ...varReads(nodes.slice(colonIndex + 1), { includeGuarded: options.includeGuarded })]),
            onNone: () =>
                nodes.some((item) => isTokenNode(item) && isTokenDelim(item.value) && RANGE_DELIMS.has(item.value[4].value))
                    ? collectStyleSegment(nodes, options)
                    : nodes.flatMap((node) =>
                          matchNode(node, {
                              onBlock: (block) => styleQueryReads(block.value, options),
                              onFunction: (fn) => (options.rangeOnly ? [] : varReads([fn], { includeGuarded: options.includeGuarded })),
                              onToken: (token) => (options.rangeOnly ? [] : Option.toArray(dashedIdentRef(token))),
                              onOther: () => [],
                          }),
                      ),
        }),
    );

const parenTokens = (fn: FunctionNode): CSSToken[] => [[TokenType.OpenParen, '(', fn.name[3], fn.name[3], undefined], ...fn.value.flatMap((part) => part.tokens()), [TokenType.CloseParen, ')', fn.endToken[2], fn.endToken[3], undefined]];

const collectMediaFeatures: (node: unknown) => readonly MediaFeature[] = Match.type<unknown>().pipe(
    Match.when(isMediaFeature, (feature) => [feature]),
    Match.when(isMediaConditionList, (list) => [...collectMediaFeatures(list.leading), ...list.list.flatMap((item) => collectMediaFeatures(item.media))]),
    Match.when(
        (item: unknown): item is { readonly media: unknown } => Predicate.isObject(item) && 'media' in item && item['media'] !== undefined,
        ({ media }) => collectMediaFeatures(media),
    ),
    Match.orElse(Array.empty<MediaFeature>),
);

const mediaFeatures = (queries: readonly MediaQuery[]): readonly MediaFeature[] => queries.flatMap((query) => (isMediaQueryInvalid(query) ? [] : collectMediaFeatures(query)));

const varReads = (nodes: readonly ComponentValue[], options?: { readonly includeGuarded?: boolean }): readonly { readonly name: string; readonly start: number; readonly end: number }[] =>
    collect(nodes, (node) => (isFunctionNode(node) ? (VAR_FN_HANDLERS[node.getName().toLowerCase()]?.(node, { rangeOnly: false, includeGuarded: options?.includeGuarded ?? false }) ?? {}) : {}));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Values = {
    PatternStringSchema,
    PatternSchema: Schema.Union([PatternStringSchema, Schema.instanceOf(RegExp)]),
    tokenize: (css: string): CSSToken[] => tokenize({ css }),
    parse,
    parseDecl,
    parseParams: (atRule: AtRule): readonly ComponentValue[] => atRuleParamCache.getOrInsertComputed(atRule, (target) => parse(target.params)),
    splitComma,
    args,
    matchNode,
    collect,
    ifClauses: (fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] =>
        Array.filterMap(
            splitByToken(fn.value, isTokenSemicolon),
            Filter.fromPredicateOption((branch) => Array.findFirstIndex(branch, isColon).pipe(Option.map((i) => ({ condition: branch.slice(0, i), value: branch.slice(i + 1) })))),
        ),
    mediaFeatures,
    mediaQueries: (node: FunctionNode | SimpleBlockNode): readonly MediaQuery[] =>
        isFunctionNode(node) ? Option.liftPredicate(parseFromTokens(node.value.flatMap((part) => part.tokens())), (queries) => mediaFeatures(queries).length > 0).pipe(Option.getOrElse(() => parseFromTokens(parenTokens(node)))) : parseFromTokens(node.tokens()),
    varReads,
    styleReads: (nodes: readonly ComponentValue[], options?: { readonly rangeOnly?: boolean; readonly includeGuarded?: boolean }): readonly { readonly name: string; readonly start: number; readonly end: number }[] =>
        collect(nodes, (node) => (isFunctionNode(node) && node.getName().toLowerCase() === 'style' ? { emit: styleQueryReads(node.value, { rangeOnly: options?.rangeOnly ?? false, includeGuarded: options?.includeGuarded ?? false }), recurse: false } : {})),
    hasAllowDiscrete: (decls: readonly Declaration[]): boolean =>
        decls.some((decl) => decl.prop.toLowerCase() === 'transition-behavior' && decl.value.toLowerCase().includes('allow-discrete') && parseDecl(decl).some((item) => isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.toLowerCase() === 'allow-discrete')),
    span,
    declarationOffset: ({ prop, raws: { prop: propRaw, between, value } }: Declaration): number => {
        const propText = readString(propRaw, 'raw');
        return (readString(propRaw, 'prefix') + (propText.length > 0 ? propText : prop) + readString(propRaw, 'suffix') + (between !== undefined && between.length > 0 ? between : ':') + readString(value, 'prefix')).length;
    },
    atRuleParamOffset: (atRule: AtRule): number => 1 + atRule.name.length + (atRule.raws.afterName?.length ?? 0),
    compileMatcher: (patterns: readonly (string | RegExp)[]): Predicate.Predicate<string> => {
        const matchers = patterns.map((pattern): Predicate.Predicate<string> => (pattern instanceof RegExp ? (s) => pattern.test(s) : Option.match(Option.flatMap(parseRegexString(pattern), Result.getSuccess), { onNone: () => (s) => s === pattern, onSome: (re) => (s) => re.test(s) })));
        return matchers.length === 0 ? () => false : (input) => matchers.some((match) => match(input));
    },
    lexer: (result: PostcssResult): Option.Option<Lexer> => Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => Predicate.isObject(value) && 'matchType' in value && Predicate.isFunction(value['matchType'])),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Values };
