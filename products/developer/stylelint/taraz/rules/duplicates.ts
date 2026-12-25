import { isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumber, isTokenNumeric, isTokenPercentage, NumberType, TokenType } from '@csstools/css-tokenizer';
import { Array, BigDecimal, Effect, Equal, Formatter, Hash, Match, Option, Predicate, Schema } from 'effect';
import type { Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import type { FixObject } from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const SIMPLE_PSEUDOS = [':active', ':checked', ':disabled', ':empty', ':enabled', ':first-child', ':focus', ':hover', ':last-child', ':link', ':root', ':visited'];
const GENERATED = [':after', ':before', '::after', '::before'];
const INTERACTIVE = [...GENERATED, ':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target'];
const COUNTERS = new Map([
    [':nth-child', { counter: 'sibling-index()', operand: 'sibling-index()' }],
    [':nth-last-child', { counter: 'calc(sibling-count() - sibling-index() + 1)', operand: '(sibling-count() - sibling-index() + 1)' }],
]);

// --- [TYPES] ---------------------------------------------------------------------------

type Point = { readonly index: BigDecimal.BigDecimal; readonly value: BigDecimal.BigDecimal; readonly unit: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const groupByKeys = <A>(items: Array.NonEmptyReadonlyArray<A> | readonly A[], ...[key, ...inner]: readonly ((item: A) => unknown)[]): readonly Array.NonEmptyReadonlyArray<A>[] =>
    key === undefined ? [items].filter((group): group is Array.NonEmptyReadonlyArray<A> => group.length > 0) : [...Map.groupBy(items, key).values()].flatMap((group) => groupByKeys(group, ...inner));

// --- [NO_DUPLICATE_RULE_BODIES]

const createValueKey = (nodes: Value['nodes'], slots?: ReadonlyMap<number, number>) =>
    Value.tokens(Value.trim(nodes, isWhiteSpaceOrCommentNode))
        .filter(([kind]) => kind !== TokenType.Comment)
        .map(([kind, raw, position]) => slots?.get(position) ?? (kind === TokenType.Whitespace ? [kind] : [kind, raw]));

const createBodyKey = (body: readonly Declaration[]) => body.map((decl) => [decl.raws.before?.trim() ?? '', Nodes.property(decl), decl.important === true, createValueKey(Value.of(decl).nodes)] as const);

const readPseudoClasses = (rule: Rule): Option.Option<readonly string[]> => {
    const isSimple = Selector.isPseudo(...SIMPLE_PSEUDOS);
    const pseudoNames = Selector.nodes(Selector.of(rule).ast).map((node) => {
        const [list] = selectorParser.isPseudo(node) ? node.nodes : [];
        const sole = list?.length === 1 ? list.first : undefined;
        const isSimpleNot = Selector.isPseudo(':not')(node) && node.length === 1 && sole !== undefined && (!selectorParser.isPseudo(sole) || isSimple(sole));
        const isPlain = !selectorParser.isPseudo(node) || isSimpleNot || (list === undefined && isSimple(node));
        const isNamespaced = 'qualifiedName' in node && node.qualifiedName('') !== '';
        const isFlagged = selectorParser.isAttribute(node) && (node.insensitive === true || node.sensitive === true);
        const isForeign = selectorParser.isString(node) || isNamespaced || isFlagged || (selectorParser.isCombinator(node) && ![' ', '+', '>', '~'].includes(node.value));
        const names = !isPlain && Selector.isPseudo(':is', ':not', ':where')(node) && list !== undefined ? [Selector.pseudoName(node)] : [];
        return isForeign || (!isPlain && names.length === 0) ? Option.none() : Option.some(names);
    });
    return Selector.of(rule).ast === undefined ? Option.none() : Option.map(Option.all(pseudoNames), (names) => Array.dedupe(names.flat()).toSorted());
};

const isSharable = (prior: Rule, rule: Rule): boolean =>
    Nodes.guards(rule).every(Nodes.isAt('container', 'layer', 'media', 'scope', 'starting-style', 'supports')) && Selector.of(prior).canonical !== Selector.of(rule).canonical && Option.exists(Option.all([readPseudoClasses(prior), readPseudoClasses(rule)]), ([left, right]) => Equal.equals(left, right));

const createFunctionKey = ({ node, signature, body, parameters, locals, results }: Stylesheet['functions'][number]) => {
    const [bound, scope] = [parameters, locals].map((names) => new Map([...names].map((name, slot) => [name, slot])));
    const key = (nodes: Value['nodes'], names = scope) => createValueKey(nodes, new Map(Value.reads(nodes).flatMap(({ name, span }) => Array.fromNullishOr(names?.get(name)).map((slot) => [span.start, slot] as const))));
    const defaults = signature.parameters.map((parameter) => Value.parse(parameter.getDefaultValue() ?? ''));
    const isOpaque = [...defaults, ...body.map((decl) => Value.of(decl).nodes)]
        .flatMap((nodes) => Value.within(nodes))
        .some((part) => Value.isCustomCall(part) || Value.isCall('inherit', 'random', 'random-item', 'style')(part) || Value.isIdent('inherit')(part) || (Value.isCall('var')(part) && Value.variable(part).target === undefined));
    const isPlain = body.every((decl) => (Nodes.isCustom(decl) || results.includes(decl)) && decl.important !== true && (decl.raws.before?.trim() ?? '') === '') && Nodes.descendants(node).every((child) => Nodes.isDeclaration(child) || Nodes.isComment(child) || Nodes.isAt('media', 'supports')(child));
    const rows = body.map((decl) => {
        const conditions = Array.takeWhile(Nodes.guards(decl), (guard) => guard !== node).map((guard) => [guard.name.toLowerCase(), createValueKey(Value.of(guard).nodes)]);
        return [scope?.get(Nodes.property(decl)) ?? Nodes.property(decl), conditions, key(Value.of(decl).nodes)];
    });
    const inputs = signature.parameters.map((parameter, index) => [parameter.getParameterType(), parameter.getDefaultValue() !== null, key(defaults[index] ?? [], bound)]);
    return isPlain && !isOpaque && results.length > 0 ? [signature.getReturnType(), inputs, rows] : undefined;
};

// --- [NO_REPEATED_VARIANT_RULES]

const readVariant = Match.fn((node: selectorParser.Node, _includeNthOfType: boolean) => node).pipe(
    Match.withReturnType<{ readonly wildcard: string; readonly variant: string | number } | undefined>(),
    Match.when(selectorParser.isAttribute, ({ operator, value = '', qualifiedAttribute, insensitive, insensitiveFlag, sensitiveFlag }) => {
        const flag = `${insensitiveFlag}${sensitiveFlag}`;
        const variant = insensitive === true ? value.replaceAll(/[A-Z]/gv, (letter) => letter.toLowerCase()) : value;
        return operator === '=' && value !== '' ? { wildcard: `[${qualifiedAttribute}=*${flag === '' ? '' : ` ${flag}`}]`, variant } : undefined;
    }),
    Match.when(selectorParser.isClassName, ({ value }) => {
        const split = value.lastIndexOf('--', value.length - 3);
        return split > 0 && /^[a-z][\w\-]*$/iv.test(value) ? { wildcard: `.${value.slice(0, split)}--*`, variant: value.slice(split + 2) } : undefined;
    }),
    Match.when(selectorParser.isPseudo, (pseudo, _node, includeNthOfType) => {
        const name = Selector.pseudoName(pseudo);
        const isIndexed = selectorParser.isRoot(pseudo.parent?.parent) && (COUNTERS.has(name) || (includeNthOfType && [':nth-of-type', ':nth-last-of-type'].includes(name)));
        const [only, ...others] = isIndexed ? Value.significant(Value.parse(pseudo.nodes.join(','))) : [];
        const { value = 0, type } = Value.token(only, isTokenNumber)?.[4] ?? {};
        return others.length === 0 && type === NumberType.Integer && Number.isSafeInteger(value) && value > 0 ? { wildcard: `${name}(*)`, variant: value } : undefined;
    }),
    Match.orElse(() => undefined),
);

const readShape = (rule: Rule) => {
    const declarations = Nodes.declarations(rule).filter((decl) => !Nodes.isCustom(decl));
    const display = Nodes.winner(declarations, 'display');
    return declarations.length < 2 ? undefined : Formatter.formatJson([declarations.map((decl) => [Nodes.property(decl), decl.important === true]), display && Value.canonical(Value.of(display).nodes).toLowerCase()]);
};

const countDistinct = <A>(items: readonly A[], key: (item: A) => unknown): number => new Set(items.map(key)).size;

// --- [INDEXED_VALUES]

const readPoint = (index: number, { parts }: Value): Point | undefined => {
    const [only, ...others] = parts;
    const isDimension = others.length === 0 && Value.token(only, isTokenDimension) !== undefined;
    const [part, ...rest] = Value.simplify(isDimension ? Value.parse(`calc(${Value.text(parts)})`) : parts, { toCanonicalUnits: true });
    const token = rest.length === 0 ? Value.token(part, isTokenNumeric) : undefined;
    const unit = Value.token(part, isTokenDimension)?.[4].unit.toLowerCase() ?? (Value.token(part, isTokenPercentage) === undefined ? '' : '%');
    return token && Option.getOrUndefined(Option.all({ index: BigDecimal.fromNumber(index), value: BigDecimal.fromNumber(token[4].value), unit: Option.some(unit) }));
};

const isNumeric = ({ parts }: Value): boolean => Value.within(parts, Predicate.not(Value.isMath)).some((part) => Value.token(part, isTokenNumeric) !== undefined);

const fitLine = (points: readonly Point[]) => {
    const [start, next] = points;
    const line = start === undefined || next === undefined ? undefined : { start, run: BigDecimal.subtract(next.index, start.index), rise: BigDecimal.subtract(next.value, start.value) };
    const isStraight = line !== undefined && points.every(({ index, value, unit }) => unit === line.start.unit && BigDecimal.equals(value.pipe(BigDecimal.subtract(line.start.value), BigDecimal.multiply(line.run)), index.pipe(BigDecimal.subtract(line.start.index), BigDecimal.multiply(line.rise))));
    return isStraight ? line : undefined;
};

const writeFormula = ({ start, run, rise }: NonNullable<ReturnType<typeof fitLine>>, { counter, operand }: Readonly<Record<'counter' | 'operand', string>>): Option.Option<string> =>
    BigDecimal.divide(rise, run).pipe(
        Option.filter((slope) => BigDecimal.equals(BigDecimal.multiply(slope, run), rise)),
        Option.map((slope) => {
            const origin = BigDecimal.subtract(start.value, BigDecimal.multiply(slope, start.index));
            const isIndex = start.unit === '' && BigDecimal.equals(slope, BigDecimal.fromBigInt(1n));
            const term = isIndex ? operand : `${BigDecimal.format(slope)}${start.unit} * ${operand}`;
            const offset = BigDecimal.isZero(origin) ? '' : ` ${BigDecimal.isNegative(origin) ? '-' : '+'} ${origin.pipe(BigDecimal.abs, BigDecimal.format)}${start.unit}`;
            return isIndex && offset === '' ? counter : `calc(${term}${offset})`;
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const duplicates = [
    defineRule('no-duplicate-rule-bodies', {
        fixable: true,
        messages: {
            repeated: (selector: string) => `These declarations repeat "${selector}". Share the block while preserving each selector's specificity`,
            repeatedPrefix: (selector: string) => `This block starts with the declarations of "${selector}". Share that prefix and keep the overrides after it`,
            repeatedFunction: (name: string) => `This function repeats the implementation of "${name}". Share the computation while preserving argument bindings`,
        },
        options: {},
        check: ({ sheet, report }) => {
            const adjacent = sheet.rules.toReversed().flatMap((rule) => {
                const prior = rule.prev();
                return Nodes.isRule(prior) && prior.source?.input === rule.source?.input && Nodes.isFlat(prior) && Nodes.isFlat(rule) ? [{ prior, rule, priorBody: Nodes.declarations(prior), body: Nodes.declarations(rule) }] : [];
            });
            const rules = adjacent
                .filter(({ prior, rule, priorBody, body }) => priorBody.length > 0 && body.length > 0 && Equal.equals(createBodyKey(priorBody), createBodyKey(body.slice(0, priorBody.length))) && isSharable(prior, rule))
                .filter(({ priorBody, body }) => !body.slice(priorBody.length).some((decl) => Value.within(Value.of(decl).nodes).some((part) => Value.isIdent('revert-rule')(part) || Value.isCustomCall(part))))
                .map(({ prior, rule, priorBody, body }) => {
                    const isWhole = body.length === priorBody.length;
                    const fix = {
                        node: rule.parent ?? rule,
                        apply: () => {
                            prior.assign({ selectors: Array.dedupe([...prior.selectors, ...rule.selectors]) });
                            prior.append(rule.nodes.filter((child) => isWhole && Nodes.isComment(child)));
                            (isWhole ? [rule] : body.slice(0, priorBody.length)).forEach((repeat) => {
                                repeat.remove();
                            });
                        },
                    };
                    const isWritten = prior.raws.selector === undefined && rule.raws.selector === undefined;
                    return report(isWhole ? 'repeated' : 'repeatedPrefix', { ...Selector.of(rule).at(), fix: isWritten ? fix : undefined }, prior.selector);
                });
            const implementations = groupByKeys(sheet.functions, ({ name }) => name).flatMap(([definition, ...others]) => (others.length === 0 ? [{ ...definition, key: createFunctionKey(definition) }] : []));
            const repeatedFunctions = groupByKeys(
                implementations.filter(({ key }) => key !== undefined),
                ({ node }) => node.parent,
                ({ key }) => Hash.hash(key),
            ).flatMap((alike) =>
                alike.flatMap(({ node, key }, index) => {
                    const earlier = alike.slice(0, index).find((other) => other.node.source?.input === node.source?.input && Equal.equals(other.key, key));
                    return earlier === undefined ? [] : [report('repeatedFunction', { node, index: 0, endIndex: Value.of(node).offset + node.params.length }, earlier.name)];
                }),
            );
            return [...rules, ...repeatedFunctions];
        },
    }),

    defineRule('no-repeated-if-expression', {
        messages: { rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} properties in one block. Reuse one custom property for the test and retain branch order and fallbacks` },
        options: { threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))) },
        check: ({ sheet, options, report }) => {
            const tests = sheet.calls('if').flatMap(({ value: { node }, call }) => {
                const conditions = Array.takeWhile(Value.branches(call), ({ condition }) => !Value.isIdent('else')(Value.significant(condition)[0])).map(({ condition }) => condition);
                return Nodes.isDeclaration(node) ? conditions.map((nodes) => ({ nodes, node, property: Nodes.property(node) })) : [];
            });
            const conditionUses = tests
                .filter(({ nodes, property }) => !Value.queries(nodes).some(({ name }) => name === property))
                .map(({ nodes, node, property }) => {
                    const [test, ...others] = Value.significant(nodes);
                    return { node, property, condition: others.length === 0 && Value.isCall('media', 'style', 'supports')(test) ? `${test.getName().toLowerCase()}(${Value.canonical(test.value)})` : Value.canonical(nodes) };
                })
                .filter(({ condition }) => condition !== '');
            return groupByKeys(
                conditionUses,
                ({ node }) => node.parent,
                ({ condition }) => condition,
            )
                .map((uses) => ({ first: uses[0], count: countDistinct(uses, ({ property }) => property) }))
                .filter(({ count }) => count >= options.threshold)
                .map(({ first, count }) => report('rejected', first.node, count, first.condition));
        },
    }),

    defineRule('no-repeated-variant-rules', {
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
        check: ({ sheet, options, report }) => {
            const members = sheet.rules.filter((rule) => !Stylesheet.isWithinLayer(rule, options.tokenLayers)).flatMap((rule) => Selector.of(rule).families((node) => readVariant(node, options.includeNthOfType)));

            const namedVariants = members.flatMap(({ family, rule, variant, ast }) => {
                const shape = Predicate.isString(variant) && !Selector.nodes(ast).some(Selector.isPseudo(...INTERACTIVE)) ? readShape(rule) : undefined;
                return shape === undefined ? [] : [{ family, rule, variant, shape }];
            });
            const variants = groupByKeys(
                namedVariants,
                ({ rule }) => rule.parent,
                ({ family }) => family,
                ({ shape }) => shape,
            )
                .map((repeats) => ({ first: repeats[0], count: countDistinct(repeats, ({ variant }) => variant) }))
                .filter(({ count }) => count > 1)
                .map(({ first, count }) => report('attribute', first.rule, count, first.family));

            const assignments = members.flatMap(({ family, rule, variant, node, ast }) => {
                const compound = Selector.compound(node);
                const isSubject = ast.nodes.flatMap(({ nodes }) => nodes.slice(-1)).some((last) => compound.includes(last)) && compound.every((part) => !selectorParser.isPseudoElement(part) || Selector.isPseudo(...GENERATED, '::marker')(part));
                const position = isSubject && selectorParser.isPseudo(node) ? COUNTERS.get(Selector.pseudoName(node)) : undefined;
                return Predicate.isNumber(variant) ? Nodes.declarations(rule).map((decl) => ({ family, rule, variant, position, decl, point: readPoint(variant, Value.of(decl)) })) : [];
            });
            const indexedRules = groupByKeys(
                assignments.filter(({ decl, point }) => point !== undefined || isNumeric(Value.of(decl))),
                ({ rule }) => rule.parent,
                ({ family }) => family,
                ({ decl }) => `${Nodes.property(decl)}${decl.important === true ? '!' : ''}`,
            )
                .map((uses) => ({ uses, count: countDistinct(uses, ({ variant }) => variant) }))
                .filter(({ uses, count }) => count >= options.minRun && countDistinct(uses, ({ point, decl }) => (point === undefined ? Value.canonical(Value.of(decl).parts) : `${BigDecimal.format(point.value)}${point.unit}`)) > 1)
                .flatMap(({ uses, count }) => {
                    const [{ rule, decl, position, family }, ...others] = uses;
                    const property = Nodes.property(decl);
                    const points = uses.flatMap(({ point }) => point ?? []);
                    const line = position !== undefined && count === uses.length && points.length === count && others.every((use) => use.position === position) ? fitLine(points) : undefined;
                    const isRun = !Nodes.isCustom(decl) && uses.every((use, index) => use.rule.nodes.length === 1 && (index === 0 || use.rule.prev() === uses[index - 1]?.rule));
                    const [fix] = Option.toArray(line !== undefined && position !== undefined && isRun ? writeFormula(line, position) : Option.none()).map((value): FixObject => ({
                        node: rule.parent ?? rule,
                        apply: () => {
                            rule.assign({ selectors: uses.map((use) => use.rule.selector) });
                            decl.assign({ value });
                            others.forEach((use) => {
                                use.rule.remove();
                            });
                        },
                    }));
                    const hooks = Nodes.isCustom(decl) ? [] : [report('indexedHooks', rule, count, property, family)];
                    return line === undefined || position === undefined ? hooks : [report('siblingIndex', { node: rule, fix }, count, property, family, position.counter)];
                });
            return [...variants, ...indexedRules];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { duplicates };
