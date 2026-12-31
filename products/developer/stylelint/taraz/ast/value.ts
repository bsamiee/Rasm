import { calcFromComponentValues, mathFunctionNames } from '@csstools/css-calc';
import { color } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, gatherNodeAncestry, isFunctionNode, isSimpleBlockNode, isTokenNode, isWhiteSpaceOrCommentNode, isWhitespaceNode, parseListOfComponentValues, sourceIndices } from '@csstools/css-parser-algorithms';
import { cloneTokens, type CSSToken, isTokenColon, isTokenComma, isTokenDimension, isTokenIdent, isTokenNumeric, isTokenPercentage, isTokenSemicolon, isTokenString, isTokenWhitespace, stringify, tokenize, TokenType } from '@csstools/css-tokenizer';
import { isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import { ident, type Lexer, parse } from 'css-tree';
import { Array, Function, Predicate, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { NodeText } from '#/ast/node-text';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Name = { readonly name: string; readonly span: ReturnType<typeof Value.span> };

class Value extends NodeText<AtRule | Declaration> {
    static readonly wide = ['inherit', 'initial', 'revert', 'revert-layer', 'revert-rule', 'unset'] as const;
    static readonly of = NodeText.cached((node: AtRule | Declaration) => (Nodes.isDeclaration(node) ? NodeText.verbatim(node.value, node.raws.value) : NodeText.verbatim(node.params, node.raws.params)), Value);

    readonly nodes = Value.parse(this.text);

    static parse(css: string): readonly ComponentValue[] {
        return parseListOfComponentValues(tokenize({ css }));
    }

    protected write(text: string): void {
        this.node.assign(Nodes.isDeclaration(this.node) ? { value: text } : { params: text });
    }

    get offset(): number {
        const { node } = this;
        return Nodes.isDeclaration(node) ? `${node.prop}${node.raws.between ?? ':'}`.length : `@${node.name}${node.raws.afterName ?? ''}`.length;
    }

    static span(part: Parameters<typeof sourceIndices>[0]) {
        const [start, end] = sourceIndices(part);
        return { start, end: end + 1 };
    }

    on(part: Parameters<typeof sourceIndices>[0], edits?: Parameters<Value['at']>[1]): ReturnType<Value['at']> {
        return this.at(Value.span(part), edits);
    }

    // --- [TEXT]

    static tokens(nodes: readonly ComponentValue[]): CSSToken[] {
        return nodes.flatMap((node) => node.tokens()).filter(Predicate.isNotUndefined);
    }

    static text(nodes: readonly ComponentValue[]): string {
        return stringify(Value.tokens(nodes));
    }

    static canonical(nodes: readonly ComponentValue[]): string {
        return Value.tokens(Value.trim(nodes, isWhiteSpaceOrCommentNode))
            .map((token) => {
                const word = isTokenIdent(token) ? token[4].value : token[1];
                const suffix = isTokenPercentage(token) ? '%' : '';
                const unit = isTokenDimension(token) ? token[4].unit : suffix;
                const text = isTokenWhitespace(token) ? ' ' : word;
                return isTokenNumeric(token) ? `${token[4].value}${unit}` : text;
            })
            .join('');
    }

    // --- [CONTENTS]

    get parts(): readonly ComponentValue[] {
        return Value.significant(this.nodes);
    }

    get idents(): ReadonlySet<string> {
        return new Set(Array.flatMapNullishOr(this.nodes, Value.ident));
    }

    get calls(): readonly FunctionNode[] {
        return Value.within(this.nodes).filter(isFunctionNode);
    }

    static within(nodes: readonly ComponentValue[], isClosed: Predicate.Predicate<ComponentValue> = Function.constFalse): readonly ComponentValue[] {
        return nodes.flatMap((node) => ((isFunctionNode(node) || isSimpleBlockNode(node)) && !isClosed(node) ? [node, ...Value.within(node.value, isClosed)] : [node]));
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

    static split(nodes: readonly ComponentValue[], isDelimiter: (token: CSSToken) => boolean): readonly (readonly ComponentValue[])[] {
        const cuts = nodes.flatMap((node, index) => (isTokenNode(node) && isDelimiter(node.value) ? [index] : []));
        return nodes.length === 0 ? [] : Array.zipWith([-1, ...cuts], [...cuts, nodes.length], (from, to) => nodes.slice(from + 1, to));
    }

    // --- [NODES]

    static token<T extends CSSToken>(node: ComponentValue | undefined, is: (token: CSSToken) => token is T): T | undefined {
        return isTokenNode(node) && is(node.value) ? node.value : undefined;
    }

    static ident(node: ComponentValue | undefined): string | undefined {
        return Value.token(node, isTokenIdent)?.[4].value.toLowerCase();
    }

    static nameOf(node: ComponentValue | undefined): string | undefined {
        return Value.token(node, isTokenIdent)?.[4].value ?? Value.token(node, isTokenString)?.[4].value;
    }

    static isIdent(...names: readonly string[]) {
        return (node: ComponentValue | undefined): boolean => names.includes(Value.ident(node) ?? '');
    }

    static dashed(node: ComponentValue | undefined): Name | undefined {
        const name = Value.token(node, isTokenIdent)?.[4].value;
        return node !== undefined && name?.startsWith('--') === true ? { name, span: Value.span(node) } : undefined;
    }

    static readonly color = Function.memoize(color);

    // --- [CALLS]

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

    static isSubstitution(node: ComponentValue | undefined): node is FunctionNode {
        return Value.isCall('attr', 'env', 'if', 'var')(node) || Value.isCustomCall(node);
    }

    static isMath(node: ComponentValue | undefined): node is FunctionNode {
        return mathFunctionNames.has(Value.callee(node) ?? '');
    }

    static args(fn: FunctionNode): readonly (readonly ComponentValue[])[] {
        return Value.split(fn.value, isTokenComma);
    }

    static readonly variable = Function.memoize((fn: FunctionNode) => {
        const comma = fn.value.findIndex((node) => Value.token(node, isTokenComma) !== undefined);
        const name = Value.significant(comma === -1 ? fn.value : fn.value.slice(0, comma));
        return { name, target: name.length === 1 ? Value.dashed(name[0]) : undefined, fallback: comma === -1 ? undefined : fn.value.slice(comma + 1) };
    });

    static branches(fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] {
        return Value.split(fn.value, isTokenSemicolon).flatMap((branch) => {
            const colon = branch.findIndex(isColon);
            return colon === -1 ? [] : [{ condition: branch.slice(0, colon), value: branch.slice(colon + 1) }];
        });
    }

    static alternatives(node: ComponentValue | undefined): readonly (readonly ComponentValue[])[] {
        const branches = Value.isCall('if')(node) ? Value.branches(node).map(({ value }) => value) : [];
        return Value.isCall('attr', 'env', 'var')(node) ? Array.fromNullishOr(Value.variable(node).fallback) : branches;
    }

    // --- [READS]

    static reads(nodes: readonly ComponentValue[]): readonly (Name & { readonly isGuarded: boolean })[] {
        return nodes
            .filter((node) => isFunctionNode(node) || isSimpleBlockNode(node))
            .flatMap((node) => {
                const read = Value.isCall('style')(node) ? Value.#queried : Value.reads;
                const variable = ({ name, target, fallback }: ReturnType<typeof Value.variable>) => [...(target === undefined ? Value.reads(name) : [{ ...target, isGuarded: fallback !== undefined }]), ...(fallback === undefined ? [] : Value.reads(fallback))];
                return Value.isCall('var')(node) ? variable(Value.variable(node)) : read(Value.isCall('url')(node) ? [] : node.value);
            });
    }

    static #queried(nodes: readonly ComponentValue[]): ReturnType<typeof Value.reads> {
        const colon = nodes.findIndex(isColon);
        const names = (colon === -1 ? nodes : nodes.slice(0, colon)).flatMap((node) =>
            (isFunctionNode(node) || isSimpleBlockNode(node)) && !Value.isCall('style', 'url', 'var')(node) ? Value.#queried(node.value) : [...Array.fromNullishOr(Value.dashed(node)).map((read) => ({ ...read, isGuarded: false })), ...Value.reads([node])],
        );
        return [...names, ...(colon === -1 ? [] : Value.reads(nodes.slice(colon)))];
    }

    static queries(nodes: readonly ComponentValue[]): ReturnType<typeof Value.reads> {
        return Value.reads(Value.within(nodes, Value.isCall('style', 'url')).filter(Value.isCall('style')));
    }

    // --- [MEDIA]

    static readonly features = Function.memoize((queries: readonly MediaQuery[]): readonly MediaFeature[] => queries.flatMap((query) => (isMediaQueryInvalid(query) ? [] : gatherNodeAncestry(query).keys().filter(isMediaFeature).toArray())));

    static readonly media = Function.memoize((source: FunctionNode | readonly ComponentValue[]): readonly MediaQuery[] => {
        const listed = parseFromTokens(Value.tokens(isFunctionNode(source) ? source.value : source));
        return isFunctionNode(source) && Value.features(listed).length === 0 ? parseFromTokens(source.tokens().with(0, [TokenType.OpenParen, '(', source.name[3], source.name[3], undefined])) : listed;
    });

    // --- [GRAMMAR]

    static simplify(nodes: readonly ComponentValue[], options?: Parameters<typeof calcFromComponentValues>[1]): readonly ComponentValue[] {
        const parts = Value.significant(nodes);
        return parts.length === 1 && Value.isMath(parts[0]) ? Value.significant(calcFromComponentValues([parseListOfComponentValues(cloneTokens(Value.tokens(parts)))], options)[0] ?? []) : parts;
    }

    static matches(lexer: Lexer, type: string, nodes: readonly ComponentValue[]): boolean {
        return lexer.matchType(type, Value.text(nodes)).error === null;
    }

    static names(lexer: Lexer, property: string, type: string, parts: readonly ComponentValue[]): readonly string[] {
        const css = parts.filter(Predicate.not(Value.isSubstitution)).map(String).join(' ');
        const value = Result.getOrUndefined(Result.try(() => parse(css, { context: 'value' })));
        const fragments = value === undefined ? [] : lexer.findValueFragments(property, value, 'Type', type);
        return fragments
            .flatMap(({ nodes }) => nodes.toArray())
            .flatMap((part) => {
                const name = part.type === 'Identifier' ? ident.decode(part.name) : undefined;
                return Array.fromNullishOr(part.type === 'String' ? part.value : name);
            });
    }

    static mismatches(lexer: Lexer, syntax: string, nodes: readonly ComponentValue[]): boolean {
        return (
            syntax !== '*' &&
            nodes.every((node) => !isSimpleBlockNode(node) && (!isFunctionNode(node) || Value.color(node) !== false)) &&
            Result.try(() => lexer.match(syntax, Value.text(nodes)).error).pipe(
                Result.map((error) => error?.name === 'SyntaxMatchError' && 'rawMessage' in error && error.rawMessage === 'Mismatch'),
                Result.getOrElse(Function.constFalse),
            )
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColon = (node: ComponentValue): boolean => Value.token(node, isTokenColon) !== undefined;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Value };
