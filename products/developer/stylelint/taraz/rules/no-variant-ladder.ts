import { calc } from '@csstools/css-calc';
import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumber, isTokenNumeric, NumberType } from '@csstools/css-tokenizer';
import { Array, BigDecimal, Effect, HashMap, HashSet, Match, Option, pipe, Schema } from 'effect';
import type { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = ReturnType<typeof Selector.families<string | number>>[number] & { readonly rule: Rule };

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERACTIVE_PSEUDOS = new Set([':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target', '::before', '::after', ':before', ':after']);
const ORIGIN_PSEUDO_ELEMENTS = new Set(['::before', '::after', ':before', ':after', '::marker']);
const BEM_NAME = /^[a-z][a-z0-9_-]*$/iu;
const ASCII_UPPER = /[A-Z]/gu;
const POSITION = new Map([
    [':nth-child', 'sibling-index()'],
    [':nth-last-child', 'calc(sibling-count() - sibling-index() + 1)'],
]);
const TYPE_POSITION = new Set([':nth-of-type', ':nth-last-of-type']);
const OPTIONS = {
    minRun: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    includeNthOfType: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectVariant = Match.fn((node: selectorParser.Node, _includeNthOfType: boolean) => node).pipe(
    Match.withReturnType<Option.Option<{ readonly wildcard: string; readonly variant: string | number }>>(),
    Match.when(selectorParser.isAttribute, ({ operator, value, qualifiedAttribute, insensitiveFlag, sensitiveFlag }) => {
        const flag = `${insensitiveFlag}${sensitiveFlag}`;
        return operator === '=' && value !== undefined && value.length > 0 ? Option.some({ wildcard: `[${qualifiedAttribute}=*${flag.length === 0 ? '' : ` ${flag}`}]`, variant: insensitiveFlag === 'i' ? value.replaceAll(ASCII_UPPER, (letter) => letter.toLowerCase()) : value }) : Option.none();
    }),
    Match.when(selectorParser.isClassName, ({ value }) => {
        const split = value.lastIndexOf('--', value.length - 3);
        return split > 0 && BEM_NAME.test(value) ? Option.some({ wildcard: `.${value.slice(0, split)}--*`, variant: value.slice(split + 2) }) : Option.none();
    }),
    Match.when(selectorParser.isPseudo, (pseudo, _node, includeNthOfType) => {
        const name = pseudo.value.toLowerCase();
        const items = POSITION.has(name) || (includeNthOfType && TYPE_POSITION.has(name)) ? Value.significant(Value.parse(pseudo.nodes.join(','))) : [];
        const [only] = items;
        return items.length === 1 && only !== undefined && isTokenNode(only) && isTokenNumber(only.value) && only.value[4].type === NumberType.Integer && Number.isSafeInteger(only.value[4].value) && only.value[4].value > 0 ? Option.some({ wildcard: `${name}(*)`, variant: only.value[4].value }) : Option.none();
    }),
    Match.orElse(() => Option.none<never>()),
);

const hasNumber = (nodes: readonly ComponentValue[]): boolean => nodes.some((node) => (isTokenNode(node) && isTokenNumeric(node.value)) || (isFunctionNode(node) && Value.isMath(node) && hasNumber(node.value)));

const step = (left: number, right: number) => BigDecimal.fromBigInt(BigInt(left) - BigInt(right));

const REPORTS = {
    string: (family: string, members: readonly Member[]) => {
        const candidates = members.flatMap(({ ast, rule, variant }) => {
            const declarations = Sheet.declarations(rule).filter((decl) => Option.isNone(Sheet.customProperty(decl)));
            const display = declarations.filter((decl) => decl.prop.toLowerCase() === 'display');
            const style = display.findLast(({ important }) => important) ?? display.at(-1);
            return declarations.length < 2 || Selector.nodes(ast).some((node) => selectorParser.isPseudo(node) && INTERACTIVE_PSEUDOS.has(node.value.toLowerCase()))
                ? []
                : [
                      {
                          rule,
                          variant,
                          signature: {
                              declarations: declarations.map(({ prop, important }) => [prop.toLowerCase(), important === true] as const),
                              display: style === undefined ? undefined : Value.text(Value.of(style)).toLowerCase(),
                          },
                      },
                  ];
        });
        return Array.match(candidates, {
            onEmpty: Array.empty,
            onNonEmpty: ([first]) =>
                pipe(
                    candidates.reduce(
                        (groups, { rule, variant, signature }) =>
                            HashMap.modifyAt(groups, signature, (held) =>
                                held.pipe(
                                    Option.match({
                                        onNone: () => ({ rule, variants: HashSet.make(variant) }),
                                        onSome: (group) => ({ ...group, variants: HashSet.add(group.variants, variant) }),
                                    }),
                                    Option.some,
                                ),
                            ),
                        HashMap.empty<typeof first.signature, { readonly rule: Rule; readonly variants: HashSet.HashSet<Member['variant']> }>(),
                    ),
                    HashMap.values,
                    Array.fromIterable,
                ).flatMap(({ rule, variants }) => {
                    const count = HashSet.size(variants);
                    return count < 2 ? [] : [{ node: rule, message: 'attribute' as const, args: [count, family] as const }];
                }),
        });
    },
    number: (family: string, members: readonly Member[], { minRun }: Pick<Schema.Struct<typeof OPTIONS>['Type'], 'minRun'>) =>
        Map.groupBy(
            members.values().flatMap(({ node, ast, variant, rule }) => {
                const compound = Selector.compound(node);
                const [selector] = ast.nodes;
                const last = selector?.last;
                const name = selectorParser.isPseudo(node) ? node.value.toLowerCase() : '';
                const counter = last !== undefined && compound.includes(last) && compound.every((part) => !selectorParser.isPseudoElement(part) || ORIGIN_PSEUDO_ELEMENTS.has(part.value.toLowerCase())) ? POSITION.get(name) : undefined;
                return typeof variant === 'number' && node.parent === selector
                    ? Sheet.declarations(rule)
                          .values()
                          .filter((decl) => Option.isNone(Sheet.customProperty(decl)))
                          .flatMap((decl) => {
                              const nodes = Value.significant(Value.of(decl));
                              const [part] = nodes;
                              const simplified = nodes.length === 1 && isFunctionNode(part) && Value.isMath(part) ? Value.significant(Value.parse(calc(part.toString()))) : nodes;
                              const [only] = simplified;
                              const sample = simplified.length === 1 && isTokenNode(only) && isTokenNumeric(only.value) ? Option.map(BigDecimal.fromNumber(only.value[4].value), (value) => ({ value, unit: isTokenDimension(only.value) ? only.value[4].unit.toLowerCase() : only.value[0] })) : Option.none();
                              return Option.isSome(sample) || hasNumber(nodes) ? [{ index: variant, rule, counter, property: decl.prop.toLowerCase(), important: decl.important === true, sample, value: Value.text(nodes) }] : [];
                          })
                    : [];
            }),
            ({ property }) => property,
        )
            .values()
            .flatMap((assignments) => Map.groupBy(assignments, ({ important }) => important).values())
            .flatMap((assignments) => {
                const count = new Set(assignments.values().map(({ index }) => index)).size;
                const [first] = assignments;
                const { counter } = first ?? {};
                const differs = count >= minRun && HashSet.size(HashSet.fromIterable(assignments.values().map(({ sample, value }) => Option.getOrElse(sample, () => value)))) > 1;
                const affine =
                    differs &&
                    counter !== undefined &&
                    count === assignments.length &&
                    assignments.every((entry) => entry.counter === counter) &&
                    Option.exists(
                        Option.all(assignments.map(({ sample, index }) => Option.map(sample, (numeric) => ({ ...numeric, index })))),
                        ([start, next, ...rest]) =>
                            start !== undefined &&
                            next !== undefined &&
                            next.unit === start.unit &&
                            rest.every(
                                ({ unit, value, index }) =>
                                    unit === start.unit &&
                                    BigDecimal.equals(
                                        value.pipe(BigDecimal.subtract(start.value), BigDecimal.multiply(step(next.index, start.index))),
                                        next.value.pipe(BigDecimal.subtract(start.value), BigDecimal.multiply(step(index, start.index))),
                                    ),
                            ),
                    );
                return first !== undefined && differs
                    ? [
                          affine
                              ? { node: first.rule, message: 'siblingIndex' as const, args: [count, first.property, family, counter] as const }
                              : { node: first.rule, message: 'indexedHooks' as const, args: [count, first.property, family] as const },
                      ]
                    : [];
            }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noVariantLadder = LintRule.make(import.meta.url, {
    messages: {
        attribute: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors`,
        siblingIndex: (count: number, prop: string, selector: string, counter: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration with ${counter} and retain the matching indices`,
        indexedHooks: (count: number, prop: string, selector: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration through a custom property and retain the index selectors`,
    },
    options: OPTIONS,
    check: ({ sheet, options }) => {
        const layers = new Set(options.tokenLayers.map((layer) => layer.toLowerCase()));
        return Map.groupBy(
            sheet.rules.values().filter((rule) => !Sheet.isWithinLayer(rule, layers)),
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
                    onNonEmpty: ([{ variant }]) => [...(typeof variant === 'number' ? REPORTS.number(family, members, options) : REPORTS.string(family, members))],
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
