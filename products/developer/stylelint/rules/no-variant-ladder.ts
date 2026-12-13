import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Option, Record, Schema } from 'effect';
import { type Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Settings = { readonly minRun: number; readonly minVariants: number; readonly minSharedProperties: number; readonly minSimilarity: number; readonly pseudos: ReadonlySet<string>; readonly tokenLayers: ReadonlySet<string> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const BEM_MODIFIER = /^(?<block>[a-z][a-z0-9-]*)--(?<mod>[a-z0-9-]+)$/iu;
const POSITIVE_INTEGER = /^\+?(?<index>[1-9]\d*)$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const attributeVariant = (node: selectorParser.Node): Option.Option<{ readonly wildcard: string; readonly variant: string }> =>
    selectorParser.isAttribute(node) && node.operator === '=' && node.value !== undefined && node.value.length > 0 ? Option.some({ wildcard: `[${node.attribute}=*]`, variant: node.value }) : Option.none();

const modifierVariant = (node: selectorParser.Node): Option.Option<{ readonly wildcard: string; readonly variant: string }> =>
    Option.liftPredicate(node, selectorParser.isClassName).pipe(
        Option.flatMap(({ value }) => Option.fromNullishOr(BEM_MODIFIER.exec(value)?.groups)),
        Option.flatMap(({ block, mod }) => Option.all({ block: Option.fromNullishOr(block), mod: Option.fromNullishOr(mod) })),
        Option.map(({ block, mod }) => ({ wildcard: `.${block}--*`, variant: mod })),
    );

const indexVariant =
    (pseudos: ReadonlySet<string>) =>
    (node: selectorParser.Node): Option.Option<{ readonly wildcard: string; readonly variant: number }> =>
        Option.liftPredicate(node, (item): item is selectorParser.Pseudo => selectorParser.isPseudo(item) && pseudos.has(item.value.toLowerCase())).pipe(
            Option.flatMap((pseudo) => Option.fromNullishOr(POSITIVE_INTEGER.exec(pseudo.nodes.join(',').trim())?.groups?.['index']).pipe(Option.map((index) => ({ wildcard: `${pseudo.value.toLowerCase()}(*)`, variant: Number.parseInt(index, 10) })))),
        );

const isInteractive = (node: selectorParser.Node): boolean => selectorParser.isPseudo(node) && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase());

const isNumeric = (decl: Declaration): boolean => Value.collect(Value.of(decl), (node) => (isTokenNode(node) && isTokenNumeric(node.value) ? { emit: [true], recurse: false } : { recurse: isFunctionNode(node) && Value.isMath(node) })).length > 0;

const families = <V extends string | number>(rules: readonly Rule[], read: (rule: Rule) => Option.Option<{ readonly family: string; readonly variant: V }>) =>
    Record.values(
        Array.groupBy(
            Array.filterMap(
                rules,
                Filter.fromPredicateOption((rule: Rule) => read(rule).pipe(Option.map(({ family, variant }) => ({ family, variant, rule })))),
            ),
            ({ family }) => family,
        ),
    );

const attributeLadders = (rules: readonly Rule[], settings: Settings) =>
    families(rules, (rule) => Option.orElse(Selector.family(rule, attributeVariant), () => Selector.family(rule, modifierVariant)).pipe(Option.filter(({ ast }) => !Selector.nodes(ast).some(isInteractive)))).flatMap((group) => {
        const members = group
            .map((member) => {
                const declarations = Sheet.declarations(member.rule);
                return {
                    ...member,
                    properties: new Set(declarations.filter((decl) => !decl.prop.startsWith('--')).map((decl) => decl.prop.toLowerCase())),
                    display: Array.findFirst(declarations, (decl) => decl.prop.toLowerCase() === 'display').pipe(Option.map((decl) => Value.text(Value.of(decl)).toLowerCase())),
                };
            })
            .filter(({ properties }) => properties.size >= settings.minSharedProperties);
        return Option.toArray(
            Array.findFirst(members, (seed) => {
                const matching = members.filter(({ properties }) => {
                    const shared = seed.properties.intersection(properties).size;
                    return shared >= settings.minSharedProperties && shared / seed.properties.union(properties).size >= settings.minSimilarity;
                });
                const variants = new Set(matching.map(({ variant }) => variant));
                return variants.size >= settings.minVariants && new Set(Array.getSomes(matching.map(({ display }) => display))).size <= 1
                    ? Array.head(matching).pipe(Option.map(({ rule, family }) => ({ node: rule, message: 'attribute' as const, args: [variants.size, family] as const })))
                    : Option.none();
            }),
        );
    });

const nthLadders = (rules: readonly Rule[], settings: Settings) =>
    families(rules, (rule) => Selector.family(rule, indexVariant(settings.pseudos))).flatMap((group) =>
        Record.values(
            Array.groupBy(
                group.flatMap(({ family, variant, rule }) => Sheet.declarations(rule).filter(isNumeric).map((decl) => ({ family, variant, rule, property: decl.prop.toLowerCase(), value: Value.text(Value.of(decl)) }))),
                ({ property }) => property,
            ),
        ).flatMap((assignments) => {
            const indices = new Set(assignments.map(({ variant }) => variant));
            const { rule, property, family } = Array.headNonEmpty(assignments);
            return indices.size >= settings.minRun && new Set(assignments.map(({ value }) => value)).size >= 2 ? [{ node: rule, message: 'nthChild' as const, args: [indices.size, property, family] as const }] : [];
        }),
    );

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
    compile: ({ includeNthOfType, tokenLayers, ...thresholds }): Settings => ({
        ...thresholds,
        pseudos: new Set(includeNthOfType ? [':nth-child', ':nth-of-type'] : [':nth-child']),
        tokenLayers: new Set(tokenLayers.map((layer) => layer.toLowerCase())),
    }),
    check: ({ sheet, options }) =>
        sheet.containers.flatMap((container) => {
            const rules = (container.nodes ?? []).filter((child): child is Rule => child instanceof Rule && !Sheet.isWithinLayer(child, options.tokenLayers));
            return [...attributeLadders(rules, options), ...nthLadders(rules, options)];
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
