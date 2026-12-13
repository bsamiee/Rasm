import { isFunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen, TokenType } from '@csstools/css-tokenizer';
import { Equal, Hash, Option } from 'effect';
import { AtRule, type Container, Declaration, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STYLE_GROUPS = new Set(['container', 'layer', 'media', 'scope', 'starting-style', 'supports']);
const SIMPLE_PSEUDOS = new Set([':active', ':checked', ':disabled', ':empty', ':enabled', ':first-child', ':focus', ':hover', ':last-child', ':link', ':root', ':visited']);
const SELECTOR_LIST_PSEUDOS = new Set([':is', ':not', ':where']);
const COMBINATORS = new Set([' ', '+', '>', '~']);
const CONTEXTUAL_FUNCTIONS = new Set(['inherit', 'random', 'random-item', 'style']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const declarations = (container: Container) => ((container.nodes ?? []).every((child) => child instanceof Declaration || child.type === 'comment') ? Sheet.declarations(container) : []);

const valueKey = (nodes: ReturnType<typeof Value.of>, bindings?: ReadonlyMap<number, number>) => {
    const parts = nodes.slice(
        nodes.findIndex((node) => !isWhiteSpaceOrCommentNode(node)),
        nodes.findLastIndex((node) => !isWhiteSpaceOrCommentNode(node)) + 1,
    );
    return parts
        .values()
        .flatMap((part) => part.tokens())
        .filter(([kind]) => kind !== TokenType.Comment)
        .map(([kind, raw, position]) => bindings?.get(position) ?? (kind === TokenType.Whitespace ? [kind] : [kind, raw]))
        .toArray();
};

const scopedValue = (nodes: ReturnType<typeof Value.of>, names: ReadonlyMap<string, number>) =>
    Option.all(
        Value.collect<ReturnType<typeof Value.dashed>>(nodes, (part) => {
            const name = isFunctionNode(part) ? part.getName() : undefined;
            const contextual = name !== undefined && (name.startsWith('--') || CONTEXTUAL_FUNCTIONS.has(name.toLowerCase()));
            const incomplete = isFunctionNode(part) && !isTokenCloseParen(part.endToken);
            const inherited = Option.contains(Value.ident(part), 'inherit');
            const variable = Value.isCall('var')(part) ? [Value.variable(part).target] : [];
            return contextual || incomplete || inherited ? { emit: [Option.none()], recurse: false } : { emit: variable };
        }),
    ).pipe(
        Option.map((reads) =>
            valueKey(
                nodes,
                new Map(
                    reads.flatMap(({ name, span }) =>
                        Option.fromUndefinedOr(names.get(name)).pipe(
                            Option.map((slot) => [span.start, slot] as const),
                            Option.toArray,
                        ),
                    ),
                ),
            ),
        ),
    );

const selectorFeatures = (rule: Rule) =>
    Selector.of(rule).ast.pipe(
        Option.map(Selector.nodes),
        Option.filter((nodes) =>
            nodes.every((node) => {
                const name = node.type === 'pseudo' ? Selector.pseudoName(node) : undefined;
                const selector = node.type !== 'string' && (!('qualifiedName' in node) || node.qualifiedName('') === '');
                const attribute = node.type !== 'attribute' || (node.insensitive !== true && node.sensitive !== true);
                const combinator = node.type !== 'combinator' || COMBINATORS.has(node.value);
                const pseudo = node.type === 'pseudo' && name !== undefined && (node.nodes.length > 0 ? SELECTOR_LIST_PSEUDOS.has(name) : SIMPLE_PSEUDOS.has(name));
                return name === undefined ? selector && attribute && combinator : pseudo;
            }),
        ),
        Option.map(
            (nodes) =>
                new Set(
                    nodes
                        .values()
                        .filter((node) => node.type === 'pseudo')
                        .flatMap((pseudo) => {
                            const name = Selector.pseudoName(pseudo);
                            const simpleNot = name === ':not' && pseudo.nodes.length === 1 && pseudo.nodes[0]?.nodes.length === 1 && pseudo.nodes[0].first.type !== 'pseudo';
                            return !simpleNot && SELECTOR_LIST_PSEUDOS.has(name) ? [name] : [];
                        }),
                ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDuplicateRuleBodies = LintRule.make(import.meta.url, {
    messages: {
        repeated: (selector: string) => `These declarations repeat "${selector}". Share the block while preserving each selector's specificity`,
        repeatedPrefix: (selector: string) => `This block starts with the declarations of "${selector}". Share that prefix and keep the overrides after it`,
        repeatedFunction: (name: string) => `This function repeats the signature and result of "${name}". Use one implementation`,
    },
    options: {},
    check: ({ sheet }) => {
        const functions = Map.groupBy(
            sheet.atRules
                .values()
                .filter(Sheet.at('function'))
                .flatMap((node) => Option.toArray(Sheet.signature(node)).map((signature) => ({ signature, node }))),
            ({ signature }) => signature.getName(),
        );
        const keys = (rule: Rule) => declarations(rule).map((decl) => [Option.getOrElse(Sheet.customProperty(decl), () => decl.prop.toLowerCase()), decl.important === true, valueKey(Value.of(decl))] as const);
        const bodies = functions
            .values()
            .flatMap((rows) => (rows.length === 1 ? rows : []))
            .flatMap(({ node, signature }) => {
                const body = declarations(node);
                const result = body.find(({ prop }) => prop.toLowerCase() === 'result');
                const names = new Map(signature.parameters.map((parameter, slot) => [parameter.getName(), slot]));
                const locals = body.flatMap((decl) => Option.toArray(Sheet.customProperty(decl)).map((name) => ({ name, decl })));
                const scope = new Map([...names, ...locals.map(({ name }, slot) => [name, names.size + slot] as const)]);
                const eligible = result !== undefined && body.length === locals.length + 1 && names.size === signature.parameters.length && scope.size === names.size + locals.length && body.every(({ important }) => important !== true);
                return eligible
                    ? Option.all({
                          parameters: Option.all(
                              signature.parameters.map((parameter) => {
                                  const type = parameter.getParameterType();
                                  const value = parameter.getDefaultValue();
                                  return value === null ? Option.some([type, null] as const) : scopedValue(Value.parse(value), names).pipe(Option.map((fallback) => [type, fallback] as const));
                              }),
                          ),
                          result: scopedValue(Value.of(result), scope),
                          locals: Option.all(locals.map(({ decl }) => scopedValue(Value.of(decl), scope))),
                      }).pipe(
                          Option.map((signatureBody) => ({ node, name: signature.getName(), key: [signature.getReturnType(), signatureBody] as const })),
                          Option.toArray,
                      )
                    : [];
            });
        return [
            ...sheet.rules
                .values()
                .flatMap((node) => {
                    const prior = node.prev();
                    return prior instanceof Rule && prior.source?.input === node.source?.input ? [[prior, node] as const] : [];
                })
                .flatMap(([prior, node]) => {
                    const prefix = keys(prior);
                    const body = keys(node);
                    const samePrefix = prefix.length > 0 && prefix.every((decl, index) => Equal.equals(decl, body[index]));
                    const style = samePrefix && Sheet.ancestors(node).every((parent) => parent.type === 'root' || parent instanceof Rule || (parent instanceof AtRule && STYLE_GROUPS.has(parent.name.toLowerCase())));
                    const compatible = style && Selector.of(prior).canonical !== Selector.of(node).canonical && Option.exists(Option.all([selectorFeatures(prior), selectorFeatures(node)]), ([left, right]) => left.size === right.size && left.isSubsetOf(right));
                    const message = prefix.length === body.length ? 'repeated' : 'repeatedPrefix';
                    return compatible ? [{ node, message, args: [prior.selector], span: { start: 0, end: Selector.of(node).source.length } } as const] : [];
                }),
            ...Map.groupBy(bodies, ({ node }) => node.parent)
                .values()
                .flatMap((scope) =>
                    Map.groupBy(scope, ({ key }) => Hash.hash(key))
                        .values()
                        .flatMap((group) =>
                            group.flatMap(({ node, key }, index) => {
                                const earlier = group.find((other, position) => position < index && other.node.source?.input === node.source?.input && Equal.equals(other.key, key));
                                return earlier === undefined ? [] : [{ node, message: 'repeatedFunction' as const, args: [earlier.name] as const, span: { start: 0, end: Value.parsed(node).offset + node.params.length } }];
                            }),
                        ),
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDuplicateRuleBodies };
