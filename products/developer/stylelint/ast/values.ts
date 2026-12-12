import { type ComponentValue, ComponentValueType, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, parseListOfComponentValues, type SimpleBlockNode, sourceIndices, type TokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenColon, isTokenComma, isTokenDelim, isTokenIdent, isTokenSemicolon, tokenize, TokenType } from '@csstools/css-tokenizer';
import { Array, Chunk, Match, Number, Option, Predicate, type Record, Result, Schema } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type CssLexer = {
    readonly matchType: (type: string, value: string) => { readonly error: unknown };
    readonly matchProperty: (property: string, value: string) => { readonly error: unknown };
    readonly dump: () => { readonly types?: Record.ReadonlyRecord<string, string> };
};

type PropertyRef = {
    readonly name: string;
    readonly start: number;
    readonly end: number;
};

type NodeHandlers<A> = {
    readonly onFunction?: (fn: FunctionNode) => A;
    readonly onBlock?: (block: SimpleBlockNode) => A;
    readonly onToken?: (token: TokenNode) => A;
    readonly onOther: () => A;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGEX_STRING = /^\/(?<pattern>.+)\/(?<flags>[a-z]*)$/u;
const RANGE_DELIMS = new Set(['<', '>']);
const declCache = new WeakMap<Declaration, readonly ComponentValue[]>();

const NODE_DISPATCH = {
    [ComponentValueType.Function]: <A>(node: ComponentValue, handlers: NodeHandlers<A>): A => (isFunctionNode(node) && handlers.onFunction !== undefined ? handlers.onFunction(node) : handlers.onOther()),
    [ComponentValueType.SimpleBlock]: <A>(node: ComponentValue, handlers: NodeHandlers<A>): A => (isSimpleBlockNode(node) && handlers.onBlock !== undefined ? handlers.onBlock(node) : handlers.onOther()),
    [ComponentValueType.Token]: <A>(node: ComponentValue, handlers: NodeHandlers<A>): A => (isTokenNode(node) && handlers.onToken !== undefined ? handlers.onToken(node) : handlers.onOther()),
    [ComponentValueType.Whitespace]: <A>(_node: ComponentValue, handlers: NodeHandlers<A>): A => handlers.onOther(),
    [ComponentValueType.Comment]: <A>(_node: ComponentValue, handlers: NodeHandlers<A>): A => handlers.onOther(),
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const PatternStringSchema = Schema.String.check(
    Schema.makeFilter((value) => Option.match(parseRegexString(value), { onNone: () => true, onSome: Result.isSuccess }), {
        expected: 'literal string or valid /pattern/flags regular expression',
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRegexString = (pattern: string): Option.Option<Result.Result<RegExp, unknown>> => Option.fromNullishOr(REGEX_STRING.exec(pattern)?.groups).pipe(Option.flatMap(({ pattern: body, flags = '' }) => Option.map(Option.fromNullishOr(body), (source) => Result.try(() => new RegExp(source, flags)))));

const readField = (value: unknown, key: string): unknown => (Predicate.isObject(value) && key in value ? value[key] : undefined);

const parse = (css: string): readonly ComponentValue[] => parseListOfComponentValues(tokenize({ css }));

const parseDecl = (declaration: Declaration): readonly ComponentValue[] => declCache.getOrInsertComputed(declaration, (decl) => parse(decl.value));

const splitByToken = (items: readonly ComponentValue[], isDelim: (token: CSSToken) => boolean): readonly (readonly ComponentValue[])[] => {
    const [groups, tail] = Array.reduce(items, [Chunk.empty<readonly ComponentValue[]>(), Chunk.empty<ComponentValue>()] as const, ([acc, current], item) =>
        isTokenNode(item) && isDelim(item.value) ? ([Chunk.append(acc, Chunk.toReadonlyArray(current)), Chunk.empty<ComponentValue>()] as const) : ([acc, Chunk.append(current, item)] as const),
    );
    return Chunk.append(groups, Chunk.toReadonlyArray(tail)).pipe(Chunk.toReadonlyArray);
};

const args = (fn: FunctionNode): readonly (readonly ComponentValue[])[] => {
    const segments = fn.value.some((item) => isTokenNode(item) && isTokenComma(item.value)) ? splitByToken(fn.value, isTokenComma) : [fn.value];
    return fn.value.length === 0 ? [] : segments;
};

const span = (node: ComponentValue): { readonly start: number; readonly end: number } => {
    const [start, end] = sourceIndices(node);
    return { start, end: end + 1 };
};

const matchNode = <A>(node: ComponentValue, handlers: NodeHandlers<A>): A => NODE_DISPATCH[node.type](node, handlers);

const collect = <A>(items: readonly ComponentValue[], visit: (node: ComponentValue) => { readonly emit?: readonly A[]; readonly recurse?: boolean }): readonly A[] =>
    items.flatMap((node) => {
        const decision = visit(node);
        const emitted = decision.emit ?? [];
        const nested = decision.recurse !== false && (isFunctionNode(node) || isSimpleBlockNode(node)) ? collect(node.value, visit) : [];
        return [...emitted, ...nested];
    });

const dashedIdentRef = (node: ComponentValue): Option.Option<PropertyRef> => (isTokenNode(node) && isTokenIdent(node.value) && node.value[4].value.startsWith('--') ? Option.some({ name: node.value[4].value, ...span(node) }) : Option.none());

const readVarFunction = (fn: FunctionNode, includeGuarded: boolean): readonly PropertyRef[] => {
    const [first, ...fallbacks] = args(fn);
    const headRefs = first !== undefined && (includeGuarded || fallbacks.length === 0) ? first.flatMap((item) => Option.toArray(dashedIdentRef(item))) : [];
    const fallbackRefs = fallbacks.length === 0 ? [] : fallbacks.flatMap((branch) => varReads(branch, { includeGuarded }));
    return fallbackRefs.length === 0 ? headRefs : [...headRefs, ...fallbackRefs];
};

const collectStyleSegment = (segment: readonly ComponentValue[], options: { readonly rangeOnly: boolean; readonly includeGuarded: boolean }): readonly PropertyRef[] =>
    collect(segment, (node) =>
        matchNode(node, {
            onFunction: (fn) =>
                Match.value(fn.getName().toLowerCase()).pipe(
                    Match.when('var', () => ({ emit: readVarFunction(fn, options.includeGuarded), recurse: false })),
                    Match.when('style', () => ({ emit: styleQueryReads(fn.value, options), recurse: false })),
                    Match.orElse(() => ({})),
                ),
            onToken: (token) => Option.match(dashedIdentRef(token), { onNone: () => ({}), onSome: (ref) => ({ emit: [ref], recurse: false }) }),
            onOther: () => ({}),
        }),
    );

const styleQueryReads = (nodes: readonly ComponentValue[], options: { readonly rangeOnly: boolean; readonly includeGuarded: boolean }): readonly PropertyRef[] =>
    Array.findFirstIndex(nodes, (item) => isTokenNode(item) && isTokenColon(item.value)).pipe(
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
                              onOther: Array.empty<PropertyRef>,
                          }),
                      ),
        }),
    );

const VAR_FN_HANDLERS: Record.ReadonlyRecord<string, (fn: FunctionNode, includeGuarded: boolean) => { readonly emit?: readonly PropertyRef[]; readonly recurse?: boolean }> = {
    url: () => ({ recurse: false }),
    var: (fn, includeGuarded) => ({ emit: readVarFunction(fn, includeGuarded), recurse: false }),
    style: (fn, includeGuarded) => ({ emit: styleQueryReads(fn.value, { rangeOnly: false, includeGuarded }), recurse: false }),
};

const varReads = (nodes: readonly ComponentValue[], options?: { readonly includeGuarded?: boolean }): readonly PropertyRef[] => {
    const includeGuarded = options?.includeGuarded ?? false;
    return collect(nodes, (node) => (isFunctionNode(node) ? (VAR_FN_HANDLERS[node.getName().toLowerCase()]?.(node, includeGuarded) ?? {}) : {}));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Values = {
    PatternStringSchema,
    PatternSchema: Schema.Union([PatternStringSchema, Schema.instanceOf(RegExp)]),
    tokenize: (css: string): CSSToken[] => tokenize({ css }),
    parenTokens: (fn: FunctionNode, innerTokens: readonly CSSToken[] = fn.value.flatMap((part) => part.tokens())): CSSToken[] => [[TokenType.OpenParen, '(', fn.name[3], fn.name[3], undefined], ...innerTokens, [TokenType.CloseParen, ')', fn.endToken[2], fn.endToken[3], undefined]],
    parse,
    parseDecl,
    args,
    matchNode,
    collect,
    ifClauses: (fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] =>
        splitByToken(fn.value, isTokenSemicolon).flatMap((branch) => {
            const colonIndex = branch.findIndex((item) => isTokenNode(item) && isTokenColon(item.value));
            return colonIndex === -1 ? [] : [{ condition: branch.slice(0, colonIndex), value: branch.slice(colonIndex + 1) }];
        }),
    varReads,
    styleReads: (nodes: readonly ComponentValue[], options?: { readonly rangeOnly?: boolean; readonly includeGuarded?: boolean }): readonly PropertyRef[] => {
        const resolved = { rangeOnly: options?.rangeOnly ?? false, includeGuarded: options?.includeGuarded ?? false };
        return collect(nodes, (node) => (isFunctionNode(node) && /^style$/iu.test(node.getName()) ? { emit: styleQueryReads(node.value, resolved), recurse: false } : {}));
    },
    hasAllowDiscrete: (decls: readonly Declaration[]): boolean => decls.some((decl) => /^transition-behavior$/iu.test(decl.prop) && /allow-discrete/iu.test(decl.value) && parseDecl(decl).some((item) => isTokenNode(item) && isTokenIdent(item.value) && /^allow-discrete$/iu.test(item.value[4].value))),
    span,
    declarationOffset: (declaration: Declaration): number => {
        const { prop, between, value } = declaration.raws;
        const propText = readField(prop, 'raw');
        const parts: readonly unknown[] = [readField(prop, 'prefix'), Predicate.isString(propText) && propText.length > 0 ? propText : declaration.prop, readField(prop, 'suffix'), between !== undefined && between.length > 0 ? between : ':', readField(value, 'prefix')];
        return Number.sumAll(parts.map((entry) => (Predicate.isString(entry) ? entry.length : 0)));
    },
    atRuleParamOffset: (atRule: AtRule): number => 1 + atRule.name.length + (atRule.raws.afterName?.length ?? 0),
    compileMatcher: (patterns: readonly (string | RegExp)[]): Predicate.Predicate<string> => {
        const matchers = patterns.map((pattern): Predicate.Predicate<string> =>
            pattern instanceof RegExp
                ? (input) => pattern.test(input)
                : parseRegexString(pattern).pipe(
                      Option.flatMap(Result.getSuccess),
                      Option.match({
                          onNone: () => (input: string) => input === pattern,
                          onSome: (compiled) => (input: string) => compiled.test(input),
                      }),
                  ),
        );
        return matchers.length === 0 ? () => false : (input) => matchers.some((match) => match(input));
    },
    lexer: (result: PostcssResult): Option.Option<CssLexer> =>
        Option.liftPredicate(result.stylelint.lexer, (value): value is CssLexer => Predicate.isObject(value) && 'matchType' in value && Predicate.isFunction(value['matchType']) && 'matchProperty' in value && Predicate.isFunction(value['matchProperty']) && 'dump' in value && Predicate.isFunction(value['dump'])),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Values };
