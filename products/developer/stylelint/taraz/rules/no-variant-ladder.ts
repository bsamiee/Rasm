import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumber, isTokenNumeric, NumberType } from '@csstools/css-tokenizer';
import { Array, Effect, Match, Option, Schema } from 'effect';
import type { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = ReturnType<typeof Selector.families<string | number>>[number] & { readonly rule: Rule };
type Options = Omit<Schema.Struct<typeof OPTIONS>['Type'], 'tokenLayers'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const ORIGIN_PSEUDO_ELEMENTS = new Set(['::before', '::after', ':before', ':after', '::marker']);
const BEM_MODIFIER = /^(?<block>[a-z][a-z0-9-]*)--(?<mod>[a-z0-9-]+)$/iu;
const ASCII_UPPER = /[A-Z]/gu;
const OPTIONS = {
    minRun: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    includeNthOfType: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    minVariants: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    minSharedProperties: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(2))),
    minSimilarity: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0.8))),
    tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectVariant = Match.fn((node: selectorParser.Node, _includeNthOfType: boolean) => node).pipe(
    Match.withReturnType<Option.Option<{ readonly wildcard: string; readonly variant: string | number }>>(),
    Match.when(selectorParser.isAttribute, ({ operator, value, qualifiedAttribute, insensitiveFlag, sensitiveFlag }) => {
        const flag = `${insensitiveFlag}${sensitiveFlag}`;
        return operator === '=' && value !== undefined && value.length > 0 ? Option.some({ wildcard: `[${qualifiedAttribute}=*${flag.length === 0 ? '' : ` ${flag}`}]`, variant: insensitiveFlag === 'i' ? value.replaceAll(ASCII_UPPER, (letter) => letter.toLowerCase()) : value }) : Option.none();
    }),
    Match.when(selectorParser.isClassName, ({ value }) =>
        Option.fromNullishOr(BEM_MODIFIER.exec(value)?.groups).pipe(
            Option.flatMap(({ block, mod }) => Option.all({ block: Option.fromNullishOr(block), mod: Option.fromNullishOr(mod) })),
            Option.map(({ block, mod }) => ({ wildcard: `.${block}--*`, variant: mod })),
        ),
    ),
    Match.when(selectorParser.isPseudo, (pseudo, _node, includeNthOfType) => {
        const name = pseudo.value.toLowerCase();
        const items = name === ':nth-child' || (includeNthOfType && name === ':nth-of-type') ? Value.significant(Value.parse(pseudo.nodes.join(','))) : [];
        const [only] = items;
        return items.length === 1 && only !== undefined && isTokenNode(only) && isTokenNumber(only.value) && only.value[4].type === NumberType.Integer && Number.isSafeInteger(only.value[4].value) && only.value[4].value > 0 ? Option.some({ wildcard: `${name}(*)`, variant: only.value[4].value }) : Option.none();
    }),
    Match.orElse(() => Option.none<never>()),
);

const hasNumber = (nodes: readonly ComponentValue[]): boolean => nodes.some((node) => (isTokenNode(node) && isTokenNumeric(node.value)) || (isFunctionNode(node) && Value.isMath(node) && hasNumber(node.value)));

const REPORTS = {
    string: (family: string, members: readonly Member[], { minSharedProperties, minSimilarity, minVariants }: Options) => {
        const candidates = members.flatMap(({ ast, rule, variant }) => {
            const declarations = Sheet.declarations(rule);
            const properties = new Set(
                declarations
                    .values()
                    .filter((decl) => !decl.prop.startsWith('--'))
                    .map((decl) => decl.prop.toLowerCase()),
            );
            return properties.size < minSharedProperties || Selector.nodes(ast).some((node) => selectorParser.isPseudo(node) && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase()))
                ? []
                : [
                      {
                          rule,
                          variant,
                          properties,
                          display: Array.findFirst(declarations, (decl) => decl.prop.toLowerCase() === 'display').pipe(Option.map((decl) => Value.text(Value.of(decl)).toLowerCase())),
                      },
                  ];
        });
        return Option.toArray(
            Array.findFirst(candidates, (seed) => {
                const matching = candidates.filter(({ properties }) => {
                    const shared = seed.properties.intersection(properties).size;
                    return shared >= minSharedProperties && shared / (seed.properties.size + properties.size - shared) >= minSimilarity;
                });
                const variants = new Set(matching.map(({ variant }) => variant)).size;
                return variants >= minVariants && new Set(matching.flatMap(({ display }) => Option.toArray(display))).size <= 1 ? Option.map(Array.head(matching), ({ rule }) => ({ node: rule, message: 'attribute' as const, args: [variants, family] as const })) : Option.none();
            }),
        );
    },
    number: (family: string, members: readonly Member[], { minRun }: Options) =>
        Map.groupBy(
            members.values().flatMap(({ node, ast, variant, rule }) => {
                const compound = Selector.compound(node);
                const last = ast.nodes[0]?.last;
                const countAll = selectorParser.isPseudo(node) && node.value.toLowerCase() === ':nth-child' && node.parent === ast.nodes[0] && last !== undefined && compound.includes(last) && compound.every((part) => !selectorParser.isPseudoElement(part) || ORIGIN_PSEUDO_ELEMENTS.has(part.value.toLowerCase()));
                return Sheet.declarations(rule).flatMap((decl) => {
                    const nodes = Value.significant(Value.of(decl));
                    const [only] = nodes;
                    const sample = nodes.length === 1 && only !== undefined && isTokenNode(only) && isTokenNumeric(only.value) && Number.isFinite(only.value[4].value) ? Option.some({ value: only.value[4].value, unit: isTokenDimension(only.value) ? only.value[4].unit.toLowerCase() : only.value[0] }) : Option.none();
                    return typeof variant === 'number' && !decl.prop.startsWith('--') && (Option.isSome(sample) || hasNumber(nodes)) ? [{ index: variant, rule, countAll, property: decl.prop.toLowerCase(), value: Value.text(nodes), sample }] : [];
                });
            }),
            ({ property }) => property,
        )
            .values()
            .flatMap((assignments) => {
                const count = new Set(assignments.map(({ index }) => index)).size;
                const [first] = assignments;
                return count < minRun || first === undefined || new Set(assignments.map(({ value }) => value)).size < 2
                    ? []
                    : [
                          {
                              node: first.rule,
                              message:
                                  count === assignments.length &&
                                  assignments.every(({ countAll }) => countAll) &&
                                  Option.exists(
                                      Option.all(assignments.map((entry) => Option.map(entry.sample, (number) => ({ ...number, index: entry.index })))),
                                      ([start, next, ...rest]) => start !== undefined && next !== undefined && next.unit === start.unit && rest.every(({ unit, value, index }) => unit === start.unit && (value - start.value) * (next.index - start.index) === (next.value - start.value) * (index - start.index)),
                                  )
                                      ? ('siblingIndex' as const)
                                      : ('indexedHooks' as const),
                              args: [count, first.property, family] as const,
                          },
                      ];
            }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noVariantLadder = LintRule.make({
    name: 'no-variant-ladder',
    messages: {
        attribute: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors`,
        siblingIndex: (count: number, prop: string, selector: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration with sibling-index() and retain the matching indices`,
        indexedHooks: (count: number, prop: string, selector: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration through a custom property and retain the index selectors`,
    },
    options: OPTIONS,
    compile: ({ tokenLayers, ...options }) => ({ options, tokenLayers: new Set(tokenLayers.map((layer) => layer.toLowerCase())) }),
    check: ({ sheet, options: { options, tokenLayers } }) =>
        Map.groupBy(
            sheet.rules.values().filter((rule) => !Sheet.isWithinLayer(rule, tokenLayers)),
            (rule) => rule.parent,
        )
            .values()
            .flatMap((rules) =>
                Map.groupBy(
                    rules.values().flatMap((rule) => Selector.families(rule, (node) => selectVariant(node, options.includeNthOfType)).map((member) => ({ ...member, rule }))),
                    ({ family }) => family,
                ).entries(),
            )
            .flatMap(([family, members]) =>
                Array.match(members, {
                    onEmpty: Array.empty,
                    onNonEmpty: ([{ variant }]) => (typeof variant === 'number' ? REPORTS.number(family, members, options) : REPORTS.string(family, members, options)),
                }),
            ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
