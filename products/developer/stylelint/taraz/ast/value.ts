import { calc, mathFunctionNames } from '@csstools/css-calc';
import { type ColorData, color } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, gatherNodeAncestry, isFunctionNode, isSimpleBlockNode, isTokenNode, isWhiteSpaceOrCommentNode, isWhitespaceNode, parseListOfComponentValues, sourceIndices, stringify } from '@csstools/css-parser-algorithms';
import { isTokenColon, isTokenComma, isTokenDelim, isTokenDimension, isTokenIdent, isTokenNumeric, isTokenSemicolon, tokenize, TokenType } from '@csstools/css-tokenizer';
import { type CustomMedia, isCustomMedia, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Option, Predicate, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { NodeText } from '#/ast/node-text';

// --- [VALUES] --------------------------------------------------------------------------

const DELIMITERS = { comma: isTokenComma, semicolon: isTokenSemicolon } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Visit<A> = { readonly emit?: readonly A[]; readonly recurse?: boolean };
type Read = { readonly name: string; readonly span: ReturnType<typeof Value.span> };

class Value extends NodeText<AtRule | Declaration> {
    static readonly wide = ['inherit', 'initial', 'revert', 'revert-layer', 'revert-rule', 'unset'] as const;
    static readonly #read = (node: AtRule | Declaration): string => (node.type === 'decl' ? NodeText.verbatim(node.value, node.raws.value) : NodeText.verbatim(node.params, node.raws.params));
    static readonly of = NodeText.cached(Value.#read, (fields): Value => new Value(fields));

    readonly nodes = Value.parse(this.text);

    static parse(css: string): readonly ComponentValue[] {
        return parseListOfComponentValues(tokenize({ css }));
    }

    protected write(text: string): void {
        this.node.assign(this.node.type === 'decl' ? { value: text } : { params: text });
    }

    get offset(): number {
        const { node } = this;
        return node.type === 'decl' ? `${node.prop}${node.raws.between ?? ':'}`.length : `@${node.name}${node.raws.afterName ?? ''}`.length;
    }

    static span(node: Parameters<typeof sourceIndices>[0]) {
        const [start, end] = sourceIndices(node);
        return { start, end: end + 1 };
    }

    on(part: Parameters<typeof sourceIndices>[0], edits?: Parameters<Value['at']>[1]): ReturnType<Value['at']> {
        return this.at(Value.span(part), edits);
    }

    // --- [CONTENTS]

    get parts(): readonly ComponentValue[] {
        return Value.significant(this.nodes);
    }

    get idents(): ReadonlySet<string> {
        return new Set(Array.getSomes(this.nodes.map(Value.ident)));
    }

    get calls(): readonly FunctionNode[] {
        return Value.calls(this.nodes);
    }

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
        return Value.split(fn.value, 'semicolon').flatMap((branch) => {
            const colon = branch.findIndex(isColon);
            return colon === -1 ? [] : [{ condition: branch.slice(0, colon), value: branch.slice(colon + 1) }];
        });
    }

    static canonical(nodes: readonly ComponentValue[]): string {
        return Value.trim(nodes, isWhiteSpaceOrCommentNode)
            .flatMap((node) => node.tokens())
            .map((token) => {
                const word = isTokenIdent(token) ? token[4].value : token[1].replace(/^\s+$/v, ' ');
                const unit = isTokenDimension(token) ? token[4].unit : token[1].replace(/^[^%]*/v, '');
                return isTokenNumeric(token) ? `${token[4].value}${unit}` : word;
            })
            .join('');
    }

    // --- [NODES]

    static callee(node: ComponentValue | undefined): string | undefined {
        const name = isFunctionNode(node) ? node.getName() : undefined;
        return name?.startsWith('--') === true ? name : name?.toLowerCase();
    }

    static isCall(...names: readonly string[]) {
        return (node: ComponentValue | undefined): node is FunctionNode => isFunctionNode(node) && names.includes(Value.callee(node) ?? '');
    }

    static isCustomCall(node: ComponentValue | undefined): node is FunctionNode {
        return isFunctionNode(node) && node.getName().startsWith('--');
    }

    static isMath(node: ComponentValue | undefined): node is FunctionNode {
        return mathFunctionNames.has(Value.callee(node) ?? '');
    }

    static ident(node: ComponentValue | undefined): Option.Option<string> {
        return isTokenNode(node) && isTokenIdent(node.value) ? Option.some(node.value[4].value.toLowerCase()) : Option.none();
    }

    static isIdent(...names: readonly string[]) {
        return (node: ComponentValue | undefined): boolean => Option.exists(Value.ident(node), (name) => names.includes(name));
    }

    static dashed(node: ComponentValue | undefined): Option.Option<Read> {
        return isTokenNode(node) && isTokenIdent(node.value) && node.value[4].value.startsWith('--') ? Option.some({ name: node.value[4].value, span: Value.span(node) }) : Option.none();
    }

    static simplify(nodes: readonly ComponentValue[], options?: Parameters<typeof calc>[1]): readonly ComponentValue[] {
        const parts = Value.significant(nodes);
        return parts.length === 1 && Value.isMath(parts[0]) ? Value.significant(Value.parse(calc(parts[0].toString(), options))) : parts;
    }

    // --- [READS]

    static variable(fn: FunctionNode): { readonly name: readonly ComponentValue[]; readonly target: Option.Option<Read>; readonly fallback: readonly ComponentValue[] | undefined } {
        const comma = fn.value.findIndex((item) => isTokenNode(item) && isTokenComma(item.value));
        const name = Value.significant(comma === -1 ? fn.value : fn.value.slice(0, comma));
        return { name, target: name.length === 1 ? Value.dashed(name[0]) : Option.none(), fallback: comma === -1 ? undefined : fn.value.slice(comma + 1) };
    }

    static reads<A>(nodes: readonly ComponentValue[], { kind, guarded = false, property, call = Array.empty }: { readonly kind: 'var' | 'style'; readonly guarded?: boolean; readonly property: (read: Read) => readonly A[]; readonly call?: (node: FunctionNode) => readonly A[] }): readonly A[] {
        const values = (parts: readonly ComponentValue[]): readonly A[] => Value.collect(parts, visit);
        const style = (parts: readonly ComponentValue[]): readonly A[] => {
            const colon = parts.findIndex(isColon);
            const isGroup = colon === -1 && !parts.some((node) => isTokenNode(node) && isTokenDelim(node.value) && /[<>]/v.test(node.value[4].value));
            const [tested, compared] = colon === -1 ? [parts, []] : [parts.slice(0, colon), parts.slice(colon + 1)];
            return [...tested.flatMap((node) => (isGroup && isSimpleBlockNode(node) ? style(node.value) : Value.collect([node], (item) => (isFunctionNode(item) ? visit(item) : { emit: Array.fromOption(Value.dashed(item)).flatMap(property) })))), ...values(compared)];
        };
        const handlers = new Map<string | undefined, (fn: FunctionNode) => Visit<A>>([
            ['url', () => ({ recurse: false })],
            ['style', (fn) => ({ emit: style(fn.value), recurse: false })],
            [
                'var',
                (fn) => {
                    const { name, target, fallback } = Value.variable(fn);
                    return { emit: [...values(name), ...(guarded || fallback === undefined ? Array.fromOption(target).flatMap(property) : []), ...values(fallback ?? [])], recurse: false };
                },
            ],
        ]);
        const visit = (node: ComponentValue): Visit<A> => (isFunctionNode(node) ? (handlers.get(Value.callee(node))?.(node) ?? { emit: call(node) }) : {});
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

    // --- [GRAMMAR]

    static color(node: ComponentValue): Option.Option<ColorData> {
        return Option.liftPredicate(color(node), (data): data is ColorData => data !== false);
    }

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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Value };
