import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumber, isTokenNumeric, isTokenPercentage, NumberType } from '@csstools/css-tokenizer';
import { Array, BigDecimal, Effect, Hash, Match, Option, Schema } from 'effect';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = ReturnType<typeof Selector.prototype.families<string | number>>[number];
type Sample = { readonly index: BigDecimal.BigDecimal; readonly value: BigDecimal.BigDecimal; readonly unit: string };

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
const ZERO = BigDecimal.fromBigInt(0n);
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

const variantGroups = (members: readonly Member[]): readonly (readonly Member[])[] => {
    const styled = members.flatMap((member) => {
        const declarations = Sheet.declarations(member.rule).filter((decl) => !Sheet.isCustom(decl));
        const display = Sheet.winner(declarations.filter((decl) => Sheet.property(decl) === 'display'));
        const shape = [declarations.map((decl) => [Sheet.property(decl), decl.important === true]), display === undefined ? '' : Value.text(Value.of(display).nodes).toLowerCase()];
        return declarations.length < 2 || Selector.nodes(member.ast).some((node) => Selector.isPseudo(node, INTERACTIVE_PSEUDOS)) ? [] : [{ member, shape: Hash.hash(shape) }];
    });
    return [...Map.groupBy(styled, ({ shape }) => shape).values()].map((group) => group.map(({ member }) => member));
};

const positionOf = ({ node, ast }: Member) => {
    const compound = Selector.compound(node);
    const last = ast.first?.last;
    return selectorParser.isPseudo(node) && last !== undefined && compound.includes(last) && compound.every((part) => !selectorParser.isPseudoElement(part) || Selector.isPseudo(part, ORIGIN_PSEUDO_ELEMENTS)) ? POSITION.get(Selector.pseudoName(node)) : undefined;
};

const assignments = (members: readonly Member[]) =>
    members.flatMap((member) =>
        Sheet.declarations(member.rule).flatMap((decl) => {
            const nodes = Value.significant(Value.of(decl).nodes);
            const simplified = nodes.length === 1 && isTokenNode(nodes[0]) && isTokenDimension(nodes[0].value) ? Value.simplify(Value.parse(`calc(${nodes[0].toString()})`), { toCanonicalUnits: true }) : Value.simplify(nodes, { toCanonicalUnits: true });
            const token = simplified.length === 1 && isTokenNode(simplified[0]) && isTokenNumeric(simplified[0].value) ? simplified[0].value : undefined;
            const unit = token !== undefined && isTokenDimension(token) ? token[4].unit.toLowerCase() : token !== undefined && isTokenPercentage(token) ? '%' : '';
            const sample = Option.all({ index: BigDecimal.fromNumber(Number(member.variant)), value: Option.flatMap(Option.fromUndefinedOr(token), (numeric) => BigDecimal.fromNumber(numeric[4].value)), unit: Option.some(unit) });
            const numeric = Value.collect(nodes, (node) => ({ emit: isTokenNode(node) && isTokenNumeric(node.value) ? [node] : [], recurse: Value.isMath(node) })).length > 0;
            return Option.isSome(sample) || numeric ? [{ ...member, decl, sample, position: positionOf(member), text: Value.text(nodes) }] : [];
        }),
    );

const progression = (samples: readonly Sample[]): Option.Option<{ readonly slope: BigDecimal.BigDecimal; readonly origin: BigDecimal.BigDecimal; readonly unit: string }> => {
    const [start, next] = samples;
    return start === undefined || next === undefined
        ? Option.none()
        : BigDecimal.divide(BigDecimal.subtract(next.value, start.value), BigDecimal.subtract(next.index, start.index)).pipe(
              Option.map((slope) => ({ slope, origin: BigDecimal.subtract(start.value, BigDecimal.multiply(slope, start.index)), unit: start.unit })),
              Option.filter(({ slope, origin, unit }) => samples.every((sample) => sample.unit === unit && BigDecimal.equals(sample.value, BigDecimal.sum(origin, BigDecimal.multiply(slope, sample.index))))),
          );
};

const expression = ({ slope, origin, unit }: Option.Option.Value<ReturnType<typeof progression>>, operand: string): string => {
    const term = unit === '' && BigDecimal.equals(slope, ONE) ? operand : `${BigDecimal.format(slope)}${unit} * ${operand}`;
    const offset = `${BigDecimal.isNegative(origin) ? '-' : '+'} ${BigDecimal.format(BigDecimal.abs(origin))}${unit}`;
    return term === 'sibling-index()' && BigDecimal.equals(origin, ZERO) ? term : `calc(${term}${BigDecimal.equals(origin, ZERO) ? '' : ` ${offset}`})`;
};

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
        const variants = (family: string, members: readonly Member[]) =>
            variantGroups(members).flatMap((group) => {
                const count = new Set(group.map(({ variant }) => variant)).size;
                return count < 2 ? [] : group.slice(0, 1).map(({ rule }) => found('attribute', rule, count, family));
            });
        const indexed = (family: string, members: readonly Member[]) =>
            [...Map.groupBy(assignments(members), ({ decl }) => `${decl.important === true}${Sheet.property(decl)}`).values()].flatMap((uses) => {
                const [first, ...rest] = uses;
                const count = new Set(uses.map(({ variant }) => variant)).size;
                const values = new Set(uses.map(({ sample, text }) => Option.match(sample, { onNone: () => text, onSome: ({ value, unit }) => `${BigDecimal.format(value)}${unit}` })));
                const position = first?.position;
                const linear = position !== undefined && count === uses.length && uses.every((use) => use.position === position) ? Option.getOrUndefined(Option.flatMap(Option.all(uses.map(({ sample }) => sample)), progression)) : undefined;
                const isRun = uses.every(({ rule, decl }, index) => rule.nodes?.length === 1 && !Sheet.isCustom(decl) && (index === 0 || rule.prev() === uses[index - 1]?.rule));
                const apply = (): void => {
                    first?.rule.assign({ selectors: uses.map(({ rule }) => rule.selector) });
                    first?.decl.assign({ value: linear === undefined || position === undefined ? first.decl.value : expression(linear, position.operand) });
                    rest.forEach(({ rule }) => rule.remove());
                };
                return first === undefined || count < options.minRun || values.size < 2 || (linear === undefined && Sheet.isCustom(first.decl))
                    ? []
                    : [
                          linear === undefined || position === undefined
                              ? found('indexedHooks', first.rule, count, Sheet.property(first.decl), family)
                              : found('siblingIndex', { node: first.rule, ...(isRun && { fix: { node: first.rule.parent ?? first.rule, apply } }) }, count, Sheet.property(first.decl), family, position.counter),
                      ];
            });
        return [...Map.groupBy(sheet.rules, ({ parent }) => parent).values()].flatMap((rules) =>
            [
                ...Map.groupBy(
                    rules.filter((rule) => !Sheet.isWithinLayer(rule, layers)).flatMap((rule) => Selector.of(rule).families((node) => selectVariant(node, options.includeNthOfType))),
                    ({ family }) => family,
                ),
            ].flatMap(([family, members]) => (typeof members[0]?.variant === 'number' ? indexed : variants)(family, members)),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noVariantLadder };
