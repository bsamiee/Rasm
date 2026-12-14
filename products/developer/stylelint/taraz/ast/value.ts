import { calc, mathFunctionNames } from '@csstools/css-calc';
import { type ColorData, color, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, gatherNodeAncestry, isFunctionNode, isSimpleBlockNode, isTokenNode, isWhiteSpaceOrCommentNode, isWhitespaceNode, parseListOfComponentValues, sourceIndices, stringify } from '@csstools/css-parser-algorithms';
import { isTokenColon, isTokenComma, isTokenDelim, isTokenDimension, isTokenIdent, isTokenSemicolon, isTokenWhitespace, tokenize, TokenType } from '@csstools/css-tokenizer';
import { type CustomMedia, isCustomMedia, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Option, Predicate, pipe, Record, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Source } from '#/ast/source';

// --- [TYPES] ---------------------------------------------------------------------------

type Visit<A> = { readonly emit?: readonly A[]; readonly recurse?: boolean };
type Read = { readonly name: string; readonly span: ReturnType<typeof Value.span> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANGE_DELIMS = new Set(['<', '>']);
const DELIMITERS = { comma: isTokenComma, semicolon: isTokenSemicolon } as const;
const COLOR_KINDS = {
    combinator: new Set([SyntaxFlag.ColorMix, SyntaxFlag.ColorMixVariadic, SyntaxFlag.ContrastColor]),
    relative: new Set([SyntaxFlag.RelativeColorSyntax, SyntaxFlag.RelativeAlphaSyntax]),
    hex: new Set([SyntaxFlag.Hex]),
    named: new Set([SyntaxFlag.NamedColor]),
    keyword: new Set([SyntaxFlag.ColorKeyword]),
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Value extends Source<AtRule | Declaration> {
    // --- [PARSING]

    static readonly #read = (node: AtRule | Declaration): string => (node.type === 'decl' ? Source.verbatim(node.value, node.raws.value) : Source.verbatim(node.params, node.raws.params));
    static readonly of = Source.cached(Value.#read, (fields): Value => new Value(fields));

    readonly nodes = Value.parse(this.source);

    static parse(css: string): readonly ComponentValue[] {
        return parseListOfComponentValues(tokenize({ css }));
    }

    protected get text(): string {
        return Value.#read(this.node);
    }

    protected set text(next: string) {
        this.node.assign(this.node.type === 'decl' ? { value: next } : { params: next });
    }

    get offset(): number {
        const { node } = this;
        return node.type === 'decl'
            ? [rawPart(node.raws['prop'], 'prefix'), rawPart(node.raws['prop'], 'raw', node.prop), rawPart(node.raws['prop'], 'suffix'), rawPart(node.raws, 'between', ':'), rawPart(node.raws.value, 'prefix')].join('').length
            : 1 + node.name.length + (node.raws.afterName?.length ?? 0);
    }

    static span(node: Parameters<typeof sourceIndices>[0]) {
        return pipe(sourceIndices(node), ([start, end]) => ({ start, end: end + 1 }));
    }

    // --- [TRAVERSAL]

    static collect<A>(nodes: readonly ComponentValue[], visit: (node: ComponentValue) => Visit<A>): readonly A[] {
        return nodes.flatMap((node) => {
            const { emit = [], recurse = true } = visit(node);
            return recurse && (isFunctionNode(node) || isSimpleBlockNode(node)) ? [...emit, ...Value.collect(node.value, visit)] : emit;
        });
    }

    static calls(nodes: readonly ComponentValue[]): readonly FunctionNode[] {
        return Value.collect(nodes, (node) => (isFunctionNode(node) ? { emit: [node] } : {}));
    }

    static significant(nodes: readonly ComponentValue[]): readonly ComponentValue[] {
        return nodes.filter(Predicate.not(isWhiteSpaceOrCommentNode));
    }

    static trim(nodes: readonly ComponentValue[], blank: Predicate.Predicate<ComponentValue> = isWhitespaceNode): readonly ComponentValue[] {
        return nodes.slice(
            nodes.findIndex((node) => !blank(node)),
            nodes.findLastIndex((node) => !blank(node)) + 1,
        );
    }

    static split(nodes: readonly ComponentValue[], by: keyof typeof DELIMITERS): readonly (readonly ComponentValue[])[] {
        const cuts = nodes.flatMap((node, index) => (isTokenNode(node) && DELIMITERS[by](node.value) ? [index] : []));
        return nodes.length === 0 ? [] : Array.zipWith([-1, ...cuts], [...cuts, nodes.length], (from, to) => nodes.slice(from + 1, to));
    }

    static args(fn: FunctionNode): readonly (readonly ComponentValue[])[] {
        return Value.split(fn.value, 'comma');
    }

    static branches(fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] {
        return Value.split(fn.value, 'semicolon').flatMap((branch) => Array.fromOption(Option.map(Array.findFirstIndex(branch, isColon), (index) => ({ condition: branch.slice(0, index), value: branch.slice(index + 1) }))));
    }

    static text(nodes: readonly ComponentValue[]): string {
        return Value.trim(nodes, isWhiteSpaceOrCommentNode)
            .flatMap((node) => node.tokens())
            .map((token) => Value.#spelling(token))
            .join('');
    }

    static #spelling(token: ReturnType<ComponentValue['tokens']>[number]): string {
        return isTokenIdent(token) ? token[4].value : isTokenWhitespace(token) ? ' ' : token[1];
    }

    // --- [TOKENS]

    static callee(node: ComponentValue | undefined): string | undefined {
        const name = isFunctionNode(node) ? node.getName() : undefined;
        return name?.startsWith('--') === true ? name : name?.toLowerCase();
    }

    static isCall(name: string) {
        return (node: ComponentValue | undefined): node is FunctionNode => Value.callee(node) === name;
    }

    static isMath(node: ComponentValue | undefined): node is FunctionNode {
        return mathFunctionNames.has(Value.callee(node) ?? '');
    }

    static simplify(nodes: readonly ComponentValue[], options?: Parameters<typeof calc>[1]): readonly ComponentValue[] {
        const parts = Value.significant(nodes);
        return parts.length === 1 && Value.isMath(parts[0]) ? Value.significant(Value.parse(calc(parts[0].toString(), options))) : parts;
    }

    static ident(node: ComponentValue | undefined): Option.Option<string> {
        return isTokenNode(node) && isTokenIdent(node.value) ? Option.some(node.value[4].value.toLowerCase()) : Option.none();
    }

    static dashed(node: ComponentValue | undefined): Option.Option<Read> {
        return isTokenNode(node) && isTokenIdent(node.value) && node.value[4].value.startsWith('--') ? Option.some({ name: node.value[4].value, span: Value.span(node) }) : Option.none();
    }

    get idents(): ReadonlySet<string> {
        return new Set(this.nodes.flatMap((node) => Array.fromOption(Value.ident(node))));
    }

    // --- [READS]

    static variable(fn: FunctionNode): { readonly name: readonly ComponentValue[]; readonly target: Option.Option<Read>; readonly fallback: readonly ComponentValue[] | undefined } {
        const separator = fn.value.findIndex((item) => isTokenNode(item) && isTokenComma(item.value));
        const name = Value.significant(separator === -1 ? fn.value : fn.value.slice(0, separator));
        return { name, target: name.length === 1 ? Value.dashed(name[0]) : Option.none(), fallback: separator === -1 ? undefined : fn.value.slice(separator + 1) };
    }

    static reads<A>(nodes: readonly ComponentValue[], { kind, guarded = false, property, call = Array.empty }: { readonly kind: 'var' | 'style'; readonly guarded?: boolean; readonly property: (read: Read) => readonly A[]; readonly call?: (node: FunctionNode) => readonly A[] }): readonly A[] {
        const symbol = (node: ComponentValue): readonly A[] => Array.fromOption(Value.dashed(node)).flatMap(property);
        const reference = (fn: FunctionNode): readonly A[] => {
            const { name, target, fallback } = Value.variable(fn);
            return [...values(name), ...(guarded || fallback === undefined ? Array.fromOption(target).flatMap(property) : []), ...values(fallback ?? [])];
        };
        const handlers = new Map<string | undefined, (fn: FunctionNode) => Visit<A>>([
            ['url', () => ({ recurse: false })],
            ['var', (fn) => ({ emit: reference(fn), recurse: false })],
            ['style', (fn) => ({ emit: style(fn.value), recurse: false })],
        ]);
        const visit = (node: ComponentValue): Visit<A> => (isFunctionNode(node) ? (handlers.get(Value.callee(node))?.(node) ?? { emit: call(node) }) : {});
        const values = (parts: readonly ComponentValue[]): readonly A[] => Value.collect(parts, visit);
        const operands = (parts: readonly ComponentValue[]): readonly A[] => Value.collect(parts, (node) => (isFunctionNode(node) ? visit(node) : { emit: symbol(node) }));
        const ranged = (parts: readonly ComponentValue[]): boolean => parts.some((node) => isTokenNode(node) && isTokenDelim(node.value) && RANGE_DELIMS.has(node.value[4].value));
        const style = (parts: readonly ComponentValue[]): readonly A[] =>
            Option.match(Array.findFirstIndex(parts, isColon), {
                onSome: (index) => [...operands(parts.slice(0, index)), ...values(parts.slice(index + 1))],
                onNone: () => (ranged(parts) ? operands(parts) : parts.flatMap((node) => (isSimpleBlockNode(node) ? style(node.value) : operands([node])))),
            });
        return kind === 'var' ? values(nodes) : Value.collect(nodes, (node) => (Value.isCall('var')(node) ? { emit: call(node) } : visit(node)));
    }

    // --- [MEDIA]

    static media(source: FunctionNode | CustomMedia | readonly ComponentValue[]): readonly MediaFeature[] {
        const tokens = isCustomMedia(source) ? [] : (isFunctionNode(source) ? source.value : source).flatMap((part) => part.tokens());
        const features = Value.#features(isCustomMedia(source) ? (source.mediaQueryList ?? []) : parseFromTokens(tokens));
        return features.length === 0 && isFunctionNode(source) ? Value.#features(parseFromTokens([[TokenType.OpenParen, '(', source.name[3], source.name[3], undefined], ...tokens, [TokenType.CloseParen, ')', source.endToken[2], source.endToken[3], undefined]])) : features;
    }

    static #features(queries: readonly MediaQuery[]): readonly MediaFeature[] {
        return queries.flatMap((query) => (isMediaQueryInvalid(query) ? [] : gatherNodeAncestry(query).keys().filter(isMediaFeature).toArray()));
    }

    // --- [COLOR]

    static color(node: ComponentValue): Option.Option<ColorData> {
        return Option.liftPredicate(color(node), (data): data is ColorData => data !== false);
    }

    static colorKind({ syntaxFlags }: ColorData) {
        return Array.findFirst(Record.keys(COLOR_KINDS), (kind) => !syntaxFlags.isDisjointFrom(COLOR_KINDS[kind])).pipe(Option.getOrElse(() => 'literal' as const));
    }

    // --- [UNITS]

    dimensions(units: ReadonlySet<string>): readonly { readonly unit: string; readonly span: Read['span'] }[] {
        return Value.collect(this.nodes, (node) => {
            const unit = isTokenNode(node) && isTokenDimension(node.value) ? node.value[4].unit.toLowerCase() : '';
            return { emit: units.has(unit) ? [{ unit, span: Value.span(node) }] : [], recurse: !Value.isCall('url')(node) };
        });
    }

    // --- [GRAMMAR]

    static matches(lexer: Lexer, type: string, nodes: readonly ComponentValue[]): boolean {
        return lexer.matchType(type, stringify([[...nodes]])).error === null;
    }

    static mismatches(lexer: Lexer, syntax: string, nodes: readonly ComponentValue[]): boolean {
        return (
            syntax !== '*' &&
            nodes.every((node) => !isSimpleBlockNode(node) && (!isFunctionNode(node) || Option.isSome(Value.color(node)))) &&
            Result.try(() => lexer.match(syntax, stringify([[...nodes]])).error).pipe(
                Result.map((error) => error?.name === 'SyntaxMatchError' && 'rawMessage' in error && error.rawMessage === 'Mismatch'),
                Result.getOrElse(() => false),
            )
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColon = (node: ComponentValue): boolean => isTokenNode(node) && isTokenColon(node.value);

const rawPart = (raws: unknown, key: 'between' | 'prefix' | 'raw' | 'suffix', fallback = ''): string => (Predicate.isObject(raws) && key in raws && Predicate.isString(raws[key]) && raws[key].length > 0 ? raws[key] : fallback);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Value };
