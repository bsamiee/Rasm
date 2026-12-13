import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Match, Option, Result, Schema } from 'effect';
import { type Node, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Value } from '#/ast/value';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHITESPACE = /\s+/gu;
const SHADOW_HINT = /:(?:host(?:-context)?|:slotted)/iu;
const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);
const parser = selectorParser();

// --- [MODELS] --------------------------------------------------------------------------

const isDirection = Schema.is(Schema.Literals(['ltr', 'rtl']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalize = (text: string): string => text.replaceAll(WHITESPACE, ' ').trim();

const parentRule = (node: Node): Option.Option<Rule> => Option.fromNullishOr(node.parent).pipe(Option.flatMap((parent) => (parent instanceof Rule ? Option.some(parent) : parentRule(parent))));

const lineage = (rule: Rule): string => Option.match(parentRule(rule), { onNone: () => rule.selector, onSome: (parent) => `${lineage(parent)}{${rule.selector}` });

const parse = Value.memo(
    (rule: Rule) => rule.selector,
    (rule: Rule) => Result.try(() => parser.astSync(rule.selector)).pipe(Result.getSuccess),
);

const resolve: (rule: Rule) => Option.Option<selectorParser.Root> = Value.memo(lineage, (rule: Rule) =>
    Option.match(parentRule(rule), {
        onNone: () => parse(rule),
        onSome: (parent) => Option.all([parse(rule), resolve(parent)]).pipe(Option.flatMap(([own, outer]) => Result.try(() => resolveNestedSelector(own, outer)).pipe(Result.getSuccess))),
    }),
);

const flatten = (items: readonly selectorParser.Node[]): readonly selectorParser.Node[] => items.flatMap((item) => (selectorParser.isContainer(item) ? [item, ...flatten(item.nodes)] : [item]));

const nodes = (ast: selectorParser.Root): readonly selectorParser.Node[] => flatten(ast.nodes);

const pseudos = (rule: Rule): readonly selectorParser.Pseudo[] => parse(rule).pipe(Option.match({ onNone: Array.empty, onSome: (ast) => nodes(ast).filter(selectorParser.isPseudo) }));

const replaceChildren = Match.type<selectorParser.Node>().pipe(
    Match.when(
        (item): item is selectorParser.Pseudo => item.type === 'pseudo' && item.nodes.length > 0,
        (pseudo) => (target: selectorParser.Node, replacement: string) => `${pseudo.rawSpaceBefore}${pseudo.value}(${pseudo.nodes.map((child) => replace(child, target, replacement)).join(',')})${pseudo.rawSpaceAfter}`,
    ),
    Match.when({ type: 'root' }, (root) => (target: selectorParser.Node, replacement: string) => root.nodes.map((child) => replace(child, target, replacement)).join(',')),
    Match.when({ type: 'selector' }, (selector) => (target: selectorParser.Node, replacement: string) => selector.nodes.map((child) => replace(child, target, replacement)).join('')),
    Match.orElse((leaf) => () => leaf.toString()),
);

const replace = (node: selectorParser.Node, target: selectorParser.Node, replacement: string): string => (node === target ? `${node.rawSpaceBefore}${replacement}${node.rawSpaceAfter}` : replaceChildren(node)(target, replacement));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Selector = {
    parse,
    resolve,
    canonical: Value.memo(lineage, (rule: Rule): string => resolve(rule).pipe(Option.match({ onNone: () => rule.selector, onSome: (ast) => ast.toString() }), normalize)),
    nodes,
    pseudos,
    compound: (node: selectorParser.Node): readonly selectorParser.Node[] => {
        const siblings = node.parent?.nodes ?? [node];
        const at = node.parent?.index(node) ?? 0;
        const isPart = (item: selectorParser.Node): boolean => !selectorParser.isCombinator(item);
        return [...Array.takeWhile(siblings.slice(0, at).toReversed(), isPart).toReversed(), node, ...Array.takeWhile(siblings.slice(at + 1), isPart)];
    },
    replace,
    family: <V extends string | number>(rule: Rule, pick: (node: selectorParser.Node) => Option.Option<{ readonly wildcard: string; readonly variant: V }>): Option.Option<{ readonly family: string; readonly variant: V; readonly ast: selectorParser.Root }> =>
        resolve(rule).pipe(
            Option.filter((ast) => ast.nodes.length === 1),
            Option.flatMap((ast) => Array.findFirst(nodes(ast), (node) => pick(node).pipe(Option.map(({ wildcard, variant }) => ({ family: normalize(replace(ast, node, wildcard)), variant, ast }))))),
        ),
    refines: (rule: Rule): boolean =>
        Option.exists(parse(rule), (ast) => ast.nodes.every((selector) => selector.nodes.some(selectorParser.isNesting) && !selector.nodes.some((node) => selectorParser.isCombinator(node) || selectorParser.isPseudoElement(node)))),
    isShadow: (rule: Rule): boolean => SHADOW_HINT.test(rule.selector) && pseudos(rule).some((pseudo) => SHADOW_PSEUDOS.has(pseudo.value.toLowerCase())),
    direction: (rule: Rule): Option.Option<'ltr' | 'rtl'> =>
        resolve(rule).pipe(
            Option.flatMap((ast) =>
                Array.findFirst(nodes(ast), (node) => (selectorParser.isPseudo(node) && node.value.toLowerCase() === ':dir' ? Option.liftPredicate(node.nodes.toString().trim().toLowerCase(), isDirection) : Option.none())),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
