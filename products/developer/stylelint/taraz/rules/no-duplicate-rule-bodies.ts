import { isFunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen, TokenType } from '@csstools/css-tokenizer';
import { Equal, Hash, Match, Option, Predicate } from 'effect';
import { AtRule, type Container, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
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
const FUNCTION_CONDITIONS = new Set(['media', 'supports']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const declarations = (container: Container) => ((container.nodes ?? []).every((child) => child instanceof Declaration || child.type === 'comment') ? Sheet.declarations(container) : []);

const functionBody = (node: AtRule, conditions: readonly AtRule[] = []): Option.Option<readonly { readonly decl: Declaration; readonly conditions: readonly AtRule[] }[]> =>
    Option.map(
        Option.all(
            (node.nodes ?? [])
                .filter((child) => child.type !== 'comment')
                .map((child): ReturnType<typeof functionBody> =>
                    child instanceof Declaration ? Option.some([{ decl: child, conditions }]) : Option.liftPredicate(child, (held): held is AtRule => held instanceof AtRule && FUNCTION_CONDITIONS.has(held.name.toLowerCase())).pipe(Option.flatMap((condition) => functionBody(condition, [...conditions, condition]))),
                ),
        ),
        (rows) => rows.flat(),
    );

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
        Option.flatMap((ast) =>
            Option.all(
                Selector.nodes(ast).map((node) =>
                    Match.value(node).pipe(
                        Match.withReturnType<Option.Option<string | undefined>>(),
                        Match.when(selectorParser.isPseudo, (pseudo) => {
                            const name = Selector.pseudoName(pseudo);
                            const [args] = pseudo.nodes;
                            const sole = args?.first;
                            const simpleNot = name === ':not' && pseudo.nodes.length === 1 && args?.nodes.length === 1 && (sole?.type !== 'pseudo' || SIMPLE_PSEUDOS.has(Selector.pseudoName(sole)));
                            return pseudo.nodes.length === 0 || simpleNot ? Option.liftPredicate(undefined, () => simpleNot || SIMPLE_PSEUDOS.has(name)) : Option.liftPredicate(name, (feature) => SELECTOR_LIST_PSEUDOS.has(feature));
                        }),
                        Match.orElse((part) => {
                            const selector = part.type !== 'string' && (!('qualifiedName' in part) || part.qualifiedName('') === '');
                            const attribute = part.type !== 'attribute' || (part.insensitive !== true && part.sensitive !== true);
                            const combinator = part.type !== 'combinator' || COMBINATORS.has(part.value);
                            return Option.liftPredicate(undefined, () => selector && attribute && combinator);
                        }),
                    ),
                ),
            ),
        ),
        Option.map((features) => new Set(features.filter(Predicate.isString))),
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
        const keys = (body: readonly Declaration[]) => body.map((decl) => [decl.raws.before?.trim() ?? '', Option.getOrElse(Sheet.customProperty(decl), () => decl.prop.toLowerCase()), decl.important === true, valueKey(Value.of(decl))] as const);
        const bodies = functions
            .values()
            .flatMap((rows) => (rows.length === 1 ? rows : []))
            .flatMap(({ node, signature }) =>
                functionBody(node).pipe(
                    Option.flatMap((body) => {
                        const names = new Map(signature.parameters.map((parameter, slot) => [parameter.getName(), slot]));
                        const declared = [...new Set(body.flatMap(({ decl }) => Option.toArray(Sheet.customProperty(decl))))].filter((name) => !names.has(name));
                        const scope = new Map([...names, ...declared.map((name, slot) => [name, names.size + slot] as const)]);
                        const eligible = body.some(({ decl }) => decl.prop.toLowerCase() === 'result');
                        return eligible
                            ? Option.all({
                                  parameters: Option.all(
                                      signature.parameters.map((parameter) => {
                                          const type = parameter.getParameterType();
                                          const value = parameter.getDefaultValue();
                                          return value === null ? Option.some([type, null] as const) : scopedValue(Value.parse(value), names).pipe(Option.map((fallback) => [type, fallback] as const));
                                      }),
                                  ),
                                  declarations: Option.all(
                                      body.map(({ decl, conditions }) => {
                                          const local = Option.flatMap(Sheet.customProperty(decl), (name) => Option.fromUndefinedOr(scope.get(name)));
                                          const subject = decl.prop.toLowerCase() === 'result' ? Option.some('result' as const) : local;
                                          return decl.important === true || Boolean(decl.raws.before?.trim())
                                              ? Option.none()
                                              : Option.all([subject, scopedValue(Value.of(decl), scope)]).pipe(Option.map(([target, value]) => [target, conditions.map((group) => [group.name.toLowerCase(), valueKey(Value.of(group))]), value] as const));
                                      }),
                                  ),
                              })
                            : Option.none();
                    }),
                    Option.map((signatureBody) => ({ node, name: signature.getName(), key: [signature.getReturnType(), signatureBody] as const })),
                    Option.toArray,
                ),
            );
        return [
            ...sheet.rules
                .values()
                .flatMap((node) => {
                    const prior = node.prev();
                    return prior instanceof Rule && prior.source?.input === node.source?.input ? [[prior, node] as const] : [];
                })
                .flatMap(([prior, node]) => {
                    const current = declarations(node);
                    const prefix = keys(declarations(prior));
                    const body = keys(current);
                    const samePrefix = prefix.length > 0 && prefix.every((decl, index) => Equal.equals(decl, body[index]));
                    const rollsBack = samePrefix && current.slice(prefix.length).some((decl) => Value.collect(Value.of(decl), (part) => ({ emit: Option.contains(Value.ident(part), 'revert-rule') || (isFunctionNode(part) && part.getName().startsWith('--')) ? [true] : [] })).length > 0);
                    const style = samePrefix && !rollsBack && Sheet.ancestors(node).every((parent) => parent.type === 'root' || parent instanceof Rule || (parent instanceof AtRule && STYLE_GROUPS.has(parent.name.toLowerCase())));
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
