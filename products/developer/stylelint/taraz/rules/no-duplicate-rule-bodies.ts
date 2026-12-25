import { isFunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen, TokenType } from '@csstools/css-tokenizer';
import { Array, Equal, Hash, Option, Predicate } from 'effect';
import type { AtRule, Container, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import type { FixObject } from 'stylelint';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [VALUES] --------------------------------------------------------------------------

const STYLE_GROUPS = new Set(['container', 'layer', 'media', 'scope', 'starting-style', 'supports']);
const SIMPLE_PSEUDOS = new Set([':active', ':checked', ':disabled', ':empty', ':enabled', ':first-child', ':focus', ':hover', ':last-child', ':link', ':root', ':visited']);
const SELECTOR_LIST_PSEUDOS = new Set([':is', ':not', ':where']);
const COMBINATORS = new Set([' ', '+', '>', '~']);
const CONTEXTUAL_FUNCTIONS = new Set(['inherit', 'random', 'random-item', 'style']);
const NEGATION = new Set([':not']);
const FUNCTION_CONDITIONS = new Set(['media', 'supports']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const flat = (container: Container) => ((container.nodes ?? []).every((child) => child.type === 'decl' || child.type === 'comment') ? Sheet.declarations(container) : []);

const functionBody = (node: AtRule, conditions: readonly AtRule[] = []): Option.Option<readonly { readonly decl: Declaration; readonly conditions: readonly AtRule[] }[]> =>
    Option.map(
        Option.all(
            (node.nodes ?? [])
                .filter((child) => child.type !== 'comment')
                .map((child): ReturnType<typeof functionBody> =>
                    child.type === 'decl' ? Option.some([{ decl: child, conditions }]) : Option.liftPredicate(child, (held): held is AtRule => held.type === 'atrule' && FUNCTION_CONDITIONS.has(held.name.toLowerCase())).pipe(Option.flatMap((condition) => functionBody(condition, [...conditions, condition]))),
                ),
        ),
        (rows) => rows.flat(),
    );

const valueKey = (nodes: Value['nodes'], bindings?: ReadonlyMap<number, number>) =>
    Value.trim(nodes, isWhiteSpaceOrCommentNode)
        .flatMap((part) => part.tokens())
        .filter(([kind]) => kind !== TokenType.Comment)
        .map(([kind, raw, position]) => bindings?.get(position) ?? (kind === TokenType.Whitespace ? [kind] : [kind, raw]));

const scopedValue = (nodes: Value['nodes'], names: ReadonlyMap<string, number>) =>
    Option.all(
        Value.collect(nodes, (part) => {
            const name = Value.callee(part);
            const opaque = name?.startsWith('--') === true || CONTEXTUAL_FUNCTIONS.has(name ?? '') || (isFunctionNode(part) && !isTokenCloseParen(part.endToken)) || Option.contains(Value.ident(part), 'inherit');
            return opaque ? { emit: [Option.none()], recurse: false } : { emit: isFunctionNode(part) && name === 'var' ? [Value.variable(part).target] : [] };
        }),
    ).pipe(Option.map((reads) => valueKey(nodes, new Map(reads.flatMap(({ name, span }) => Array.fromNullishOr(names.get(name)).map((slot) => [span.start, slot] as const))))));

const selectorFeatures = (rule: Rule) =>
    Selector.of(rule).ast.pipe(
        Option.flatMap((ast) =>
            Option.all(
                Selector.nodes(ast).map((node) => {
                    const [list] = selectorParser.isPseudo(node) ? node.nodes : [];
                    const sole = list?.length === 1 ? list.first : undefined;
                    const simpleNot = Selector.isPseudo(node, NEGATION) && node.length === 1 && sole !== undefined && (!selectorParser.isPseudo(sole) || Selector.isPseudo(sole, SIMPLE_PSEUDOS));
                    const required = selectorParser.isPseudo(node) && list !== undefined && !simpleNot ? Selector.pseudoName(node) : undefined;
                    const supported = required === undefined ? !selectorParser.isPseudo(node) || simpleNot || Selector.isPseudo(node, SIMPLE_PSEUDOS) : SELECTOR_LIST_PSEUDOS.has(required);
                    const portable = node.type !== 'string' && (!('qualifiedName' in node) || node.qualifiedName('') === '') && (!selectorParser.isAttribute(node) || (node.insensitive !== true && node.sensitive !== true)) && (!selectorParser.isCombinator(node) || COMBINATORS.has(node.value));
                    return supported && portable ? Option.some(required) : Option.none();
                }),
            ),
        ),
        Option.map((features) => new Set(features.filter(Predicate.isString))),
    );

const declarationKeys = (body: readonly Declaration[]) => body.map((decl) => [decl.raws.before?.trim() ?? '', Sheet.property(decl), decl.important === true, valueKey(Value.of(decl).nodes)] as const);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDuplicateRuleBodies = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        repeated: (selector: string) => `These declarations repeat "${selector}". Share the block while preserving each selector's specificity`,
        repeatedPrefix: (selector: string) => `This block starts with the declarations of "${selector}". Share that prefix and keep the overrides after it`,
        repeatedFunction: (name: string) => `This function repeats the implementation of "${name}". Share the computation while preserving argument bindings`,
    },
    options: {},
    check: ({ sheet, found }) => {
        const functions = Map.groupBy(
            sheet.at('function').flatMap((node) => Array.fromOption(Sheet.signature(Value.of(node))).map((signature) => ({ name: signature.getName(), signature, node }))),
            ({ name }) => name,
        );
        const bodies = [...functions.values()]
            .flatMap((rows) => (rows.length === 1 ? rows : []))
            .flatMap(({ name, node, signature }) =>
                functionBody(node).pipe(
                    Option.flatMap((body) => {
                        const names = signature.parameters.map((parameter) => parameter.getName());
                        const slots = (from: readonly string[]): ReadonlyMap<string, number> => new Map(Array.dedupe(from).map((parameter, slot) => [parameter, slot]));
                        const scope = slots([...names, ...body.flatMap(({ decl }) => (Sheet.isCustom(decl) ? [Sheet.property(decl)] : []))]);
                        return Option.all([
                            Option.all(signature.parameters.map((parameter) => Option.all([Option.some(parameter.getParameterType()), Option.fromNullishOr(parameter.getDefaultValue()).pipe(Option.match({ onNone: () => Option.some(null), onSome: (value) => scopedValue(Value.parse(value), slots(names)) }))]))),
                            Option.all(
                                body.map(({ decl, conditions }) =>
                                    Option.all([
                                        Option.liftPredicate(scope.get(Sheet.property(decl)) ?? Sheet.property(decl), (subject) => (subject === 'result' || typeof subject === 'number') && decl.important !== true && (decl.raws.before?.trim() ?? '') === ''),
                                        Option.some(conditions.map((group) => [group.name.toLowerCase(), valueKey(Value.of(group).nodes)])),
                                        scopedValue(Value.of(decl).nodes, scope),
                                    ]),
                                ),
                            ),
                        ]);
                    }),
                    Option.filter(([, body]) => body.some(([subject]) => subject === 'result')),
                    Option.map((key) => ({ name, node, key: [signature.getReturnType(), ...key] as const })),
                    Array.fromOption,
                ),
            );
        return [
            ...sheet.rules.toReversed().flatMap((node) => {
                const previous = node.prev();
                const prior = previous?.type === 'rule' && previous.source?.input === node.source?.input ? previous : undefined;
                const prefix = prior === undefined ? [] : flat(prior);
                const current = prefix.length === 0 ? [] : flat(node);
                const remaining = current.slice(prefix.length);
                const shares =
                    prior !== undefined &&
                    prefix.length > 0 &&
                    Equal.equals(declarationKeys(prefix), declarationKeys(current.slice(0, prefix.length))) &&
                    !remaining.some((decl) => Value.collect(Value.of(decl).nodes, (part) => ({ emit: Option.contains(Value.ident(part), 'revert-rule') || Value.callee(part)?.startsWith('--') === true ? [part] : [] })).length > 0) &&
                    Sheet.guards(node).every(({ name }) => STYLE_GROUPS.has(name.toLowerCase())) &&
                    Selector.of(prior).canonical !== Selector.of(node).canonical &&
                    Option.exists(Option.all([selectorFeatures(prior), selectorFeatures(node)]), ([left, right]) => left.size === right.size && left.isSubsetOf(right));
                const fix: FixObject = {
                    node: node.parent ?? node,
                    apply: () => {
                        prior?.assign({ selectors: Array.dedupe([...prior.selectors, ...node.selectors]) });
                        prior?.append(node.nodes.filter((child) => remaining.length === 0 && child.type === 'comment'));
                        (remaining.length === 0 ? [node] : current.slice(0, prefix.length)).forEach((repeat) => {
                            repeat.remove();
                        });
                    },
                };
                return shares ? [found(remaining.length === 0 ? 'repeated' : 'repeatedPrefix', { ...Selector.of(node).at({ start: 0, end: Selector.of(node).source.length }), ...(prior.raws.selector === undefined && node.raws.selector === undefined && { fix }) }, prior.selector)] : [];
            }),
            ...[...Map.groupBy(bodies, ({ node }) => node.parent).values()]
                .flatMap((scope) => [...Map.groupBy(scope, ({ key }) => Hash.hash(key)).values()])
                .flatMap((group) =>
                    group.flatMap(({ node, key }, index) =>
                        Array.fromNullishOr(group.slice(0, index).find((other) => other.node.source?.input === node.source?.input && Equal.equals(other.key, key))).map((earlier) => found('repeatedFunction', { node, index: 0, endIndex: Value.of(node).offset + node.params.length }, earlier.name)),
                    ),
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDuplicateRuleBodies };
