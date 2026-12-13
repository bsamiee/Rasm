import { mathFunctionNames } from '@csstools/css-calc';
import { type ColorData, color, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, gatherNodeAncestry, isFunctionNode, isSimpleBlockNode, isTokenNode, isWhiteSpaceOrCommentNode, parseListOfComponentValues, type SimpleBlockNode, sourceIndices, stringify, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenColon, isTokenComma, isTokenDelim, isTokenDimension, isTokenIdent, isTokenSemicolon, isTokenWhitespace, type TokenIdent, tokenize, TokenType } from '@csstools/css-tokenizer';
import { type CustomMedia, isCustomMedia, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parseFromTokens } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Data, Filter, Option, Predicate, pipe, Record, Result } from 'effect';
import { type AtRule, Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Visit<A> = { readonly emit?: readonly A[]; readonly recurse?: boolean };
type Read = { readonly name: string; readonly span: ReturnType<typeof Value.span> };

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

class Value extends Data.Class<{ readonly node: Declaration | AtRule; readonly source: string; readonly nodes: readonly ComponentValue[] }> {
    // --- [PARSING]

    static readonly #held = new WeakMap<Declaration | AtRule, Value>();

    static parse(css: string): readonly ComponentValue[] {
        return parseListOfComponentValues(tokenize({ css }));
    }

    static parsed(node: Declaration | AtRule): Value {
        const source = Value.#source(node);
        const held = Value.#held.get(node);
        return held?.source === source
            ? held
            : pipe(new Value({ node, source, nodes: Value.parse(source) }), (parsed) => {
                  Value.#held.set(node, parsed);
                  return parsed;
              });
    }

    static of(node: Declaration | AtRule): readonly ComponentValue[] {
        return Value.parsed(node).nodes;
    }

    static #source(node: Declaration | AtRule): string {
        return pipe(node instanceof Declaration ? { text: node.value, raw: node.raws.value } : { text: node.params, raw: node.raws.params }, ({ text, raw }) => (raw?.value === text ? raw.raw : text));
    }

    // --- [TRAVERSAL]

    static collect<A>(nodes: readonly ComponentValue[], visit: (node: ComponentValue) => Visit<A>): readonly A[] {
        return nodes.flatMap((node) => {
            const { emit, recurse = true } = visit(node);
            const children = recurse && (isFunctionNode(node) || isSimpleBlockNode(node)) ? Value.collect(node.value, visit) : [];
            return emit === undefined ? children : [...emit, ...children];
        });
    }

    static match<A>(node: ComponentValue, { onOther, onFunction = onOther, onBlock = onOther, onToken = onOther }: { readonly onFunction?: (fn: FunctionNode) => A; readonly onBlock?: (block: SimpleBlockNode) => A; readonly onToken?: (token: TokenNode) => A; readonly onOther: () => A }): A {
        return Option.liftPredicate(node, isFunctionNode).pipe(
            Option.map(onFunction),
            Option.orElse(() => Option.map(Option.liftPredicate(node, isSimpleBlockNode), onBlock)),
            Option.orElse(() => Option.map(Option.liftPredicate(node, isTokenNode), onToken)),
            Option.getOrElse(onOther),
        );
    }

    static significant(nodes: readonly ComponentValue[]): readonly ComponentValue[] {
        return nodes.filter(Predicate.not(isWhiteSpaceOrCommentNode));
    }

    static split(nodes: readonly ComponentValue[], by: keyof typeof DELIMITERS): readonly (readonly ComponentValue[])[] {
        return Array.match(nodes, {
            onEmpty: Array.empty,
            onNonEmpty: () =>
                pipe(
                    nodes.flatMap((node, index) => (isTokenNode(node) && DELIMITERS[by](node.value) ? [index] : [])),
                    (cuts) => Array.zip([-1, ...cuts], [...cuts, nodes.length]).map(([from, to]) => nodes.slice(from + 1, to)),
                ),
        });
    }

    static args(fn: FunctionNode): readonly (readonly ComponentValue[])[] {
        return Value.split(fn.value, 'comma');
    }

    static branches(fn: FunctionNode): readonly { readonly condition: readonly ComponentValue[]; readonly value: readonly ComponentValue[] }[] {
        return Array.filterMap(
            Value.split(fn.value, 'semicolon'),
            Filter.fromPredicateOption((branch) => Option.map(Array.findFirstIndex(branch, isColon), (index) => ({ condition: branch.slice(0, index), value: branch.slice(index + 1) }))),
        );
    }

    static text(nodes: readonly ComponentValue[]): string {
        const isSignificant = Predicate.not(isWhiteSpaceOrCommentNode);
        return nodes
            .slice(nodes.findIndex(isSignificant), nodes.findLastIndex(isSignificant) + 1)
            .values()
            .flatMap((node) => node.tokens())
            .map((token) => (isTokenWhitespace(token) ? ' ' : token[1]))
            .toArray()
            .join('');
    }

    // --- [TOKENS]

    static isCall(name: string) {
        return (node: ComponentValue): node is FunctionNode => isFunctionNode(node) && node.getName().toLowerCase() === name;
    }

    static isMath(fn: FunctionNode): boolean {
        return mathFunctionNames.has(fn.getName().toLowerCase());
    }

    static ident(node: ComponentValue): Option.Option<string> {
        return Option.map(Value.#identToken(node), (token) => token[4].value.toLowerCase());
    }

    static dashed(node: ComponentValue): Option.Option<Read> {
        return Value.#identToken(node).pipe(
            Option.filter((token) => token[4].value.startsWith('--')),
            Option.map((token) => ({ name: token[4].value, span: Value.span(node) })),
        );
    }

    static #identToken(node: ComponentValue): Option.Option<TokenIdent> {
        return isTokenNode(node) ? Option.liftPredicate(node.value, isTokenIdent) : Option.none();
    }

    get idents(): ReadonlySet<string> {
        return new Set(Array.filterMap(this.nodes, Filter.fromPredicateOption(Value.ident)));
    }

    static idents(node: Declaration | AtRule): ReadonlySet<string> {
        return Value.parsed(node).idents;
    }

    // --- [READS]

    static variable(fn: FunctionNode) {
        const separator = fn.value.findIndex((item) => isTokenNode(item) && isTokenComma(item.value));
        const name = Value.significant(separator === -1 ? fn.value : fn.value.slice(0, separator));
        const [literal] = name;
        return {
            name,
            target: name.length === 1 && literal !== undefined ? Value.dashed(literal) : Option.none<Read>(),
            fallback: separator === -1 ? undefined : fn.value.slice(separator + 1),
        };
    }

    static reads<A>(
        nodes: readonly ComponentValue[],
        {
            kind,
            guarded = false,
            property,
            call = Array.empty,
        }: {
            readonly kind: 'var' | 'style';
            readonly guarded?: boolean;
            readonly property: (read: Read) => readonly A[];
            readonly call?: (node: FunctionNode) => readonly A[];
        },
    ): readonly A[] {
        const reader = new Reader({ guarded, property, call });
        return Value.collect(nodes, (node) => (isFunctionNode(node) ? reader.handle(node, kind) : {}));
    }

    // --- [MEDIA]

    static media(source: FunctionNode | CustomMedia | readonly ComponentValue[]): readonly MediaFeature[] {
        return isCustomMedia(source)
            ? Value.#features(source.mediaQueryList ?? [])
            : pipe(
                  isFunctionNode(source) ? source.value : source,
                  (nodes) => nodes.flatMap((part) => part.tokens()),
                  (tokens) => {
                      const features = Value.#features(parseFromTokens(tokens));
                      return features.length === 0 && isFunctionNode(source) ? Value.#features(parseFromTokens([[TokenType.OpenParen, '(', source.name[3], source.name[3], undefined], ...tokens, [TokenType.CloseParen, ')', source.endToken[2], source.endToken[3], undefined]])) : features;
                  },
              );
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

    static dimensions(nodes: readonly ComponentValue[], units: ReadonlySet<string>): readonly { readonly unit: string; readonly span: ReturnType<typeof Value.span> }[] {
        return Value.collect(nodes, (node) =>
            Value.match<Visit<{ readonly unit: string; readonly span: ReturnType<typeof Value.span> }>>(node, {
                onFunction: (fn) => (Value.isCall('url')(fn) ? SKIP : {}),
                onToken: (token) =>
                    Option.liftPredicate(token.value, isTokenDimension).pipe(
                        Option.map((dimension) => dimension[4].unit.toLowerCase()),
                        Option.filter((unit) => units.has(unit)),
                        Option.match({ onNone: () => ({}), onSome: (unit) => ({ emit: [{ unit, span: Value.span(token) }], recurse: false }) }),
                    ),
                onOther: () => ({}),
            }),
        );
    }

    // --- [LEXER]

    static lexer(result: PostcssResult): Option.Option<Lexer> {
        return Option.liftPredicate(result.stylelint.lexer, (value): value is Lexer => Predicate.hasProperty(value, 'matchType') && Predicate.isFunction(value.matchType));
    }

    static matches(result: PostcssResult, type: string, nodes: readonly ComponentValue[]): boolean {
        return Option.exists(Value.lexer(result), (lexer) => lexer.matchType(type, stringify([[...nodes]])).error === null);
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

    // --- [POSITIONS]

    static span(node: Parameters<typeof sourceIndices>[0]) {
        return pipe(sourceIndices(node), ([start, end]) => ({ start, end: end + 1 }));
    }

    get offset(): number {
        return this.node instanceof Declaration
            ? [rawPart(this.node.raws['prop'], 'prefix'), rawPart(this.node.raws['prop'], 'raw', this.node.prop), rawPart(this.node.raws['prop'], 'suffix'), rawPart(this.node.raws, 'between', ':'), rawPart(this.node.raws.value, 'prefix')].join('').length
            : 1 + this.node.name.length + (this.node.raws.afterName?.length ?? 0);
    }

    at({ start, end }: ReturnType<typeof Value.span>): ReturnType<typeof Value.span> {
        return { start: this.offset + start, end: this.offset + end };
    }

    static at(node: Declaration | AtRule, span: ReturnType<typeof Value.span>): ReturnType<typeof Value.span> {
        return Value.parsed(node).at(span);
    }

    // --- [FIXES]

    static readonly #shifts = new WeakMap<Value, Map<number, number>>();

    fix(...edits: readonly (ReturnType<typeof Value.span> & { readonly text: string })[]): () => void {
        return () => {
            const shifts = Value.#shifts.getOrInsertComputed(this, () => new Map());
            const next = edits.reduceRight((source, { start, end, text }) => {
                const shift = shifts.entries().reduce((total, [offset, length]) => (offset <= start ? total + length : total), 0);
                return `${source.slice(0, start + shift)}${text}${source.slice(end + shift)}`;
            }, Value.#source(this.node));
            edits.forEach(({ start, end, text }) => {
                shifts.set(end, text.length - (end - start));
            });
            this.node.assign(this.node instanceof Declaration ? { value: next } : { params: next });
        };
    }
}

class Reader<A> extends Data.Class<{
    readonly guarded: boolean;
    readonly property: (read: Read) => readonly A[];
    readonly call: (node: FunctionNode) => readonly A[];
}> {
    // --- [DISPATCH]

    static readonly #calls = new Map<string, <Output>(fn: FunctionNode, reader: Reader<Output>) => Visit<Output>>([
        ['attr', (fn, reader) => ({ emit: reader.fallback(fn.value), recurse: false })],
        ['url', () => SKIP],
        ['var', (fn, reader) => ({ emit: reader.reference(fn), recurse: false })],
        ['style', (fn, reader) => ({ emit: reader.style(fn.value), recurse: false })],
    ]);

    handle(fn: FunctionNode, kind: 'var' | 'style' = 'var'): Visit<A> {
        const name = fn.getName().toLowerCase();
        return (kind === 'var' || name !== 'var' ? Reader.#calls.get(name)?.(fn, this) : undefined) ?? { emit: this.call(fn) };
    }

    // --- [WALK]

    reference(fn: FunctionNode): readonly A[] {
        const { name, target, fallback } = Value.variable(fn);
        return [...this.fallback(name), ...(this.guarded || fallback === undefined ? Option.toArray(target).flatMap(this.property) : []), ...this.fallback(fallback ?? [])];
    }

    fallback(nodes: readonly ComponentValue[]): readonly A[] {
        return Value.collect(nodes, (node) => (isFunctionNode(node) ? this.handle(node) : {}));
    }

    segment(nodes: readonly ComponentValue[]): readonly A[] {
        return Value.collect(nodes, (node) => (isFunctionNode(node) ? this.handle(node) : { emit: Option.toArray(Value.dashed(node)).flatMap(this.property) }));
    }

    style(nodes: readonly ComponentValue[]): readonly A[] {
        return Option.match(Array.findFirstIndex(nodes, isColon), {
            onSome: (index) => [...this.segment(nodes.slice(0, index)), ...this.fallback(nodes.slice(index + 1))],
            onNone: () =>
                nodes.some((node) => isTokenNode(node) && isTokenDelim(node.value) && RANGE_DELIMS.has(node.value[4].value))
                    ? this.segment(nodes)
                    : nodes.flatMap((node) =>
                          Value.match<readonly A[]>(node, {
                              onBlock: (block) => this.style(block.value),
                              onFunction: (fn) => this.fallback([fn]),
                              onToken: (token) => Option.toArray(Value.dashed(token)).flatMap(this.property),
                              onOther: Array.empty,
                          }),
                      ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColon = (node: ComponentValue): boolean => isTokenNode(node) && isTokenColon(node.value);

const rawPart = (raws: unknown, key: 'between' | 'prefix' | 'raw' | 'suffix', fallback = ''): string => (Predicate.isObject(raws) && key in raws && Predicate.isString(raws[key]) && raws[key].length > 0 ? raws[key] : fallback);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Value };
