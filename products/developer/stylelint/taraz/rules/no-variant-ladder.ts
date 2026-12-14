import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumber, isTokenNumeric, NumberType, TokenType } from '@csstools/css-tokenizer';
import { Array, BigDecimal, Effect, Hash, Match, Option, Schema } from 'effect';
import selectorParser from 'postcss-selector-parser';
import type { FixObject } from 'stylelint';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PSEUDO_ELEMENTS = [':after', ':before', '::after', '::before'];
const ORIGIN_PSEUDO_ELEMENTS = new Set([...PSEUDO_ELEMENTS, '::marker']);
const INTERACTIVE_PSEUDOS = new Set([...PSEUDO_ELEMENTS, ':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target']);
const BEM_NAME = /^[a-z][\w-]*$/iu;
const ASCII_UPPER = /[A-Z]/gu;
const POSITION = new Map([
    [':nth-child', { counter: 'sibling-index()', operand: 'sibling-index()' }],
    [':nth-last-child', { counter: 'calc(sibling-count() - sibling-index() + 1)', operand: '(sibling-count() - sibling-index() + 1)' }],
]);
const TYPE_POSITION = new Set([':nth-of-type', ':nth-last-of-type']);
const SUFFIX = new Map<string, string>([
    [TokenType.Number, ''],
    [TokenType.Percentage, '%'],
]);
const ONE = BigDecimal.fromBigInt(1n);

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectVariant = Match.fn((node: selectorParser.Node, _includeNthOfType: boolean) => node).pipe(
    Match.withReturnType<Option.Option<{ readonly wildcard: string; readonly variant: string | number }>>(),
    Match.when(selectorParser.isAttribute, ({ operator, value = '', qualifiedAttribute, insensitiveFlag, sensitiveFlag }) => {
        const flag = `${insensitiveFlag}${sensitiveFlag}`;
        return operator === '=' && value.length > 0 ? Option.some({ wildcard: `[${qualifiedAttribute}=*${flag.length === 0 ? '' : ` ${flag}`}]`, variant: insensitiveFlag === 'i' ? value.replaceAll(ASCII_UPPER, (letter) => letter.toLowerCase()) : value }) : Option.none();
    }),
    Match.when(selectorParser.isClassName, ({ value }) => {
        const split = value.lastIndexOf('--', value.length - 3);
        return split > 0 && BEM_NAME.test(value) ? Option.some({ wildcard: `.${value.slice(0, split)}--*`, variant: value.slice(split + 2) }) : Option.none();
    }),
    Match.when(selectorParser.isPseudo, (pseudo, _node, includeNthOfType) => {
        const name = Selector.pseudoName(pseudo);
        const indexed = selectorParser.isRoot(pseudo.parent?.parent) && (POSITION.has(name) || (includeNthOfType && TYPE_POSITION.has(name)));
        const [only, ...rest] = indexed ? Value.significant(Value.parse(pseudo.nodes.join(','))) : [];
        return rest.length === 0 && isTokenNode(only) && isTokenNumber(only.value) && only.value[4].type === NumberType.Integer && Number.isSafeInteger(only.value[4].value) && only.value[4].value > 0 ? Option.some({ wildcard: `${name}(*)`, variant: only.value[4].value }) : Option.none();
    }),
    Match.orElse(() => Option.none<never>()),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noVariantLadder = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        attribute: (count: number, family: string) => `Found ${count} variant rules on "${family}" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors`,
        siblingIndex: (count: number, prop: string, selector: string, counter: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration with ${counter} and retain the matching indices`,
        indexedHooks: (count: number, prop: string, selector: string) => `Found ${count} indexed rules assigning "${prop}" on "${selector}". Share the declaration through a custom property and retain the index selectors`,
    },
    options: {
        minRun: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
        includeNthOfType: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
    },
    check: ({ sheet, options, found }) => {
        const layers = new Set(options.tokenLayers.map((layer) => layer.toLowerCase()));
        return [...Map.groupBy(sheet.rules, ({ parent }) => parent).values()].flatMap((rules) => {
            const families = Map.groupBy(
                rules.filter((rule) => !Sheet.isWithinLayer(rule, layers)).flatMap((rule) => Selector.of(rule).families((node) => selectVariant(node, options.includeNthOfType))),
                ({ family }) => family,
            );
            return [...families].flatMap(([family, members]) => {
                const shapes = Map.groupBy(
                    members.filter(({ variant, ast }) => typeof variant === 'string' && !Selector.nodes(ast).some((node) => Selector.isPseudo(node, INTERACTIVE_PSEUDOS))),
                    ({ rule }) => {
                        const declarations = Sheet.declarations(rule).filter((decl) => !Sheet.isCustom(decl));
                        const display = Sheet.winner(declarations.filter((decl) => Sheet.property(decl) === 'display'));
                        return declarations.length < 2 ? undefined : Hash.hash([declarations.map((decl) => [Sheet.property(decl), decl.important === true]), display === undefined ? '' : Value.text(Value.of(display).nodes).toLowerCase()]);
                    },
                );
                const assignments = members.flatMap(({ variant, rule, node, ast }) => {
                    const compound = Selector.compound(node);
                    const isOrigin = ast.nodes.flatMap(({ nodes }) => nodes.slice(-1)).some((last) => compound.includes(last)) && compound.every((part) => !selectorParser.isPseudoElement(part) || Selector.isPseudo(part, ORIGIN_PSEUDO_ELEMENTS));
                    return (typeof variant === 'number' ? Sheet.declarations(rule) : []).flatMap((decl) => {
                        const nodes = Value.significant(Value.of(decl).nodes);
                        const [only] = nodes.length === 1 ? nodes : [];
                        const canonical = isTokenNode(only) && isTokenDimension(only.value) ? Value.parse(`calc(${only.toString()})`) : nodes;
                        const [part, ...rest] = Value.simplify(canonical, { toCanonicalUnits: true });
                        const token = rest.length === 0 && isTokenNode(part) && isTokenNumeric(part.value) ? part.value : undefined;
                        const sample = Option.all({
                            index: BigDecimal.fromNumber(Number(variant)),
                            value: Option.fromUndefinedOr(token).pipe(Option.flatMap((numeric) => BigDecimal.fromNumber(numeric[4].value))),
                            unit: Option.fromUndefinedOr(token).pipe(Option.map((numeric) => (isTokenDimension(numeric) ? numeric[4].unit.toLowerCase() : numeric[0]))),
                        });
                        const numeric = Value.collect(nodes, (item) => ({ emit: isTokenNode(item) && isTokenNumeric(item.value) ? [item] : [], recurse: Value.isMath(item) })).length > 0;
                        return Option.isSome(sample) || numeric ? [{ variant, rule, decl, sample, position: isOrigin && selectorParser.isPseudo(node) ? POSITION.get(Selector.pseudoName(node)) : undefined, text: Value.text(nodes) }] : [];
                    });
                });
                return [
                    ...[...shapes].flatMap(([shape, group]) => {
                        const count = shape === undefined ? 0 : new Set(group.map(({ variant }) => variant)).size;
                        return count < 2 ? [] : group.slice(0, 1).map(({ rule }) => found('attribute', rule, count, family));
                    }),
                    ...[...Map.groupBy(assignments, ({ decl }) => Hash.hash([Sheet.property(decl), decl.important === true])).values()].flatMap((uses) => {
                        const count = new Set(uses.map(({ variant }) => variant)).size;
                        const values = new Set(uses.map(({ sample, text }) => Option.match(sample, { onNone: () => text, onSome: ({ value, unit }) => `${BigDecimal.format(value)}${unit}` })));
                        const isRun = uses.every(({ rule }, index) => rule.nodes.length === 1 && (index === 0 || rule.prev() === uses[index - 1]?.rule));
                        return (count < options.minRun || values.size < 2 ? [] : uses.slice(0, 1)).flatMap(({ rule, decl, position }) => {
                            const property = Sheet.property(decl);
                            const points = position !== undefined && count === uses.length && uses.every((use) => use.position === position) ? Array.getSomes(uses.map(({ sample }) => sample)) : [];
                            const [start, next] = points.length === uses.length ? points : [];
                            const line = Option.all([Option.fromUndefinedOr(start), Option.fromUndefinedOr(next)]).pipe(
                                Option.map(([from, to]) => ({ from, run: to.index.pipe(BigDecimal.subtract(from.index)), rise: to.value.pipe(BigDecimal.subtract(from.value)) })),
                                Option.filter(({ from, run, rise }) => points.every(({ unit, value, index }) => unit === from.unit && BigDecimal.equals(value.pipe(BigDecimal.subtract(from.value), BigDecimal.multiply(run)), index.pipe(BigDecimal.subtract(from.index), BigDecimal.multiply(rise))))),
                            );
                            const fix = line.pipe(
                                Option.filter(() => isRun && !Sheet.isCustom(decl)),
                                Option.flatMap(({ from, run, rise }) =>
                                    BigDecimal.divide(rise, run).pipe(
                                        Option.filter((slope) => BigDecimal.equals(slope.pipe(BigDecimal.multiply(run)), rise)),
                                        Option.map((slope) => ({ slope, unit: SUFFIX.get(from.unit) ?? from.unit, origin: from.value.pipe(BigDecimal.subtract(slope.pipe(BigDecimal.multiply(from.index)))) })),
                                    ),
                                ),
                                Option.map(({ slope, unit, origin }): FixObject => {
                                    const operand = position?.operand ?? '';
                                    const term = unit === '' && BigDecimal.equals(slope, ONE) ? operand : `${BigDecimal.format(slope)}${unit} * ${operand}`;
                                    const offset = BigDecimal.isZero(origin) ? '' : ` ${BigDecimal.isNegative(origin) ? '-' : '+'} ${origin.pipe(BigDecimal.abs, BigDecimal.format)}${unit}`;
                                    const value = `${term}${offset}`;
                                    return {
                                        node: rule.parent ?? rule,
                                        apply: () => {
                                            rule.assign({ selectors: uses.map((use) => use.rule.selector) });
                                            decl.assign({ value: value === operand && !operand.startsWith('(') ? value : `calc(${value})` });
                                            uses.slice(1).forEach((use) => {
                                                use.rule.remove();
                                            });
                                        },
                                    };
                                }),
                                Option.getOrUndefined,
                            );
                            const hooks = Sheet.isCustom(decl) ? [] : [found('indexedHooks', rule, count, property, family)];
                            return Option.isNone(line) || position === undefined ? hooks : [found('siblingIndex', { node: rule, ...(fix && { fix }) }, count, property, family, position.counter)];
                        });
                    }),
                ];
            });
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
