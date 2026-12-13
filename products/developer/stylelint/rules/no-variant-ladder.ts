import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Option, pipe, Record, Schema } from 'effect';
import type { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const BEM_MODIFIER = /^(?<block>[a-z][a-z0-9-]*)--(?<mod>[a-z0-9-]+)$/iu;
const POSITIVE_INTEGER = /^\+?(?<index>[1-9]\d*)$/u;
const VARIANTS: readonly ((node: selectorParser.Node) => Option.Option<{ readonly wildcard: string; readonly variant: string }>)[] = [
    (node) => (selectorParser.isAttribute(node) && node.operator === '=' && node.value !== undefined && node.value.length > 0 ? Option.some({ wildcard: `[${node.attribute}=*]`, variant: node.value }) : Option.none()),
    (node) =>
        Option.liftPredicate(node, selectorParser.isClassName).pipe(
            Option.flatMap(({ value }) => Option.fromNullishOr(BEM_MODIFIER.exec(value)?.groups)),
            Option.flatMap(({ block, mod }) => Option.all({ block: Option.fromNullishOr(block), mod: Option.fromNullishOr(mod) })),
            Option.map(({ block, mod }) => ({ wildcard: `.${block}--*`, variant: mod })),
        ),
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const families = <V extends string | number>(rules: readonly Rule[], read: (rule: Rule) => Option.Option<{ readonly family: string; readonly variant: V }>) =>
    Record.values(
        Array.groupBy(
            Array.filterMap(
                rules,
                Filter.fromPredicateOption((rule: Rule) => Option.map(read(rule), ({ family, variant }) => ({ family, variant, rule }))),
            ),
            ({ family }) => family,
        ),
    );

const LADDERS = {
    attribute: (rules: readonly Rule[], { minSharedProperties, minSimilarity, minVariants }: { readonly minSharedProperties: number; readonly minSimilarity: number; readonly minVariants: number }) =>
        families(rules, (rule) => Array.findFirst(VARIANTS, (pick) => Selector.family(rule, pick)).pipe(Option.filter(({ ast }) => !Selector.nodes(ast).some((node) => selectorParser.isPseudo(node) && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase())))))
            .map((group) =>
                group
                    .map((member) =>
                        pipe(Sheet.declarations(member.rule), (declarations) => ({
                            ...member,
                            properties: new Set(declarations.filter((decl) => !decl.prop.startsWith('--')).map((decl) => decl.prop.toLowerCase())),
                            display: Array.findFirst(declarations, (decl) => decl.prop.toLowerCase() === 'display').pipe(Option.map((decl) => Value.text(Value.of(decl)).toLowerCase())),
                        })),
                    )
                    .filter(({ properties }) => properties.size >= minSharedProperties),
            )
            .flatMap((members) =>
                Option.toArray(
                    Array.findFirst(members, (seed) =>
                        pipe(
                            members.filter(({ properties }) => pipe(seed.properties.intersection(properties).size, (shared) => shared >= minSharedProperties && shared / seed.properties.union(properties).size >= minSimilarity)),
                            (matching) =>
                                pipe(new Set(matching.map(({ variant }) => variant)).size, (variants) =>
                                    variants >= minVariants &&
                                    new Set(
                                        Array.filterMap(
                                            matching,
                                            Filter.fromPredicateOption(({ display }) => display),
                                        ),
                                    ).size <= 1
                                        ? Option.map(Array.head(matching), ({ rule, family }) => ({ node: rule, message: 'attribute' as const, args: [variants, family] as const }))
                                        : Option.none(),
                                ),
                        ),
                    ),
                ),
            ),
    nthChild: (rules: readonly Rule[], { pseudos, minRun }: { readonly pseudos: ReadonlySet<string>; readonly minRun: number }) =>
        families(rules, (rule) =>
            Selector.family(rule, (node) =>
                Option.liftPredicate(node, (item): item is selectorParser.Pseudo => selectorParser.isPseudo(item) && pseudos.has(item.value.toLowerCase())).pipe(
                    Option.flatMap((pseudo) => Option.map(Option.fromNullishOr(POSITIVE_INTEGER.exec(pseudo.nodes.join(',').trim())?.groups?.['index']), (index) => ({ wildcard: `${pseudo.value.toLowerCase()}(*)`, variant: Number.parseInt(index, 10) }))),
                ),
            ),
        )
            .flatMap((group) =>
                Record.values(
                    Array.groupBy(
                        group.flatMap((member) =>
                            Sheet.declarations(member.rule)
                                .filter((decl) => Value.collect(Value.of(decl), (node) => (isTokenNode(node) && isTokenNumeric(node.value) ? { emit: [node], recurse: false } : { recurse: isFunctionNode(node) && Value.isMath(node) })).length > 0)
                                .map((decl) => ({ ...member, property: decl.prop.toLowerCase(), value: Value.text(Value.of(decl)) })),
                        ),
                        ({ property }) => property,
                    ),
                ),
            )
            .flatMap((assignments) =>
                pipe(new Set(assignments.map(({ variant }) => variant)).size, (indices) =>
                    indices >= minRun && new Set(assignments.map(({ value }) => value)).size >= 2 ? [pipe(Array.headNonEmpty(assignments), ({ rule, property, family }) => ({ node: rule, message: 'nthChild' as const, args: [indices, property, family] as const }))] : [],
                ),
            ),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noVariantLadder = LintRule.make({
    name: 'no-variant-ladder',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/if',
    messages: {
        attribute: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties; parameterize with custom-property hooks, if(), typed attr(), or relative colors`,
        nthChild: (count: number, prop: string, selector: string) => `Found ${count} indexed :nth-* rules assigning "${prop}" on "${selector}"; collapse into one algebraic rule with sibling-index()`,
    },
    options: {
        minRun: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
        includeNthOfType: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        minVariants: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
        minSharedProperties: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(2))),
        minSimilarity: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0.8))),
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
    },
    compile: ({ includeNthOfType, tokenLayers, ...thresholds }) => ({
        ...thresholds,
        pseudos: new Set(includeNthOfType ? [':nth-child', ':nth-of-type'] : [':nth-child']),
        tokenLayers: new Set(tokenLayers.map((layer) => layer.toLowerCase())),
    }),
    check: ({ sheet, options }) =>
        Map.groupBy(
            sheet.rules.filter((rule) => !Sheet.isWithinLayer(rule, options.tokenLayers)),
            (rule) => rule.parent,
        )
            .values()
            .flatMap((rules) => [...LADDERS.attribute(rules, options), ...LADDERS.nthChild(rules, options)]),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
