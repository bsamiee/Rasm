import { isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen, isTokenDimension, isTokenNumber, isTokenNumeric, isTokenPercentage, NumberType, TokenType } from '@csstools/css-tokenizer';
import { Array, BigDecimal, Effect, Equal, Formatter, Hash, Match, Option, Predicate, Schema } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import type { FixObject } from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] ------------------------------------------------------------------------

const SIMPLE_PSEUDOS = [':active', ':checked', ':disabled', ':empty', ':enabled', ':first-child', ':focus', ':hover', ':last-child', ':link', ':root', ':visited'];
const GENERATED = [':after', ':before', '::after', '::before'];
const INTERACTIVE = [...GENERATED, ':hover', ':focus', ':focus-visible', ':focus-within', ':active', ':disabled', ':enabled', ':checked', ':indeterminate', ':popover-open', ':open', ':visited', ':target'];
const COUNTERS = new Map([
    [':nth-child', { counter: 'sibling-index()', operand: 'sibling-index()' }],
    [':nth-last-child', { counter: 'calc(sibling-count() - sibling-index() + 1)', operand: '(sibling-count() - sibling-index() + 1)' }],
]);

// --- [TYPES] -------------------------------------------------------------------------

type Point = { readonly index: BigDecimal.BigDecimal; readonly value: BigDecimal.BigDecimal; readonly unit: string };

// --- [OPERATIONS] --------------------------------------------------------------------

// --- [NO_DUPLICATE_RULE_BODIES]

const valueKey = (nodes: Value['nodes'], bindings?: ReadonlyMap<number, number>) =>
    Value.trim(nodes, isWhiteSpaceOrCommentNode)
        .flatMap((part) => part.tokens())
        .filter(([kind]) => kind !== TokenType.Comment)
        .map(([kind, raw, position]) => bindings?.get(position) ?? (kind === TokenType.Whitespace ? [kind] : [kind, raw]));

const prefixOf = ({ raws }: Declaration): string => raws.before?.trim() ?? '';

// --- [RULES]

const declarationKeys = (body: readonly Declaration[]) => body.map((decl) => [prefixOf(decl), Nodes.property(decl), decl.important === true, valueKey(Value.of(decl).nodes)] as const);

const selectorFeatures = (rule: Rule): Option.Option<ReadonlySet<string>> => {
    const features = Array.fromOption(Selector.of(rule).ast)
        .flatMap(Selector.nodes)
        .map((node) => {
            const [list] = selectorParser.isPseudo(node) ? node.nodes : [];
            const sole = list?.length === 1 ? list.first : undefined;
            const isSimple = Selector.isPseudo(...SIMPLE_PSEUDOS);
            const isSimpleNot = Selector.isPseudo(':not')(node) && node.length === 1 && sole !== undefined && (!selectorParser.isPseudo(sole) || isSimple(sole));
            const isPlain = !selectorParser.isPseudo(node) || isSimpleNot || (list === undefined && isSimple(node));
            const isNamespaced = 'qualifiedName' in node && node.qualifiedName('') !== '';
            const isFlagged = selectorParser.isAttribute(node) && (node.insensitive === true || node.sensitive === true);
            const isForeign = node.type === 'string' || isNamespaced || isFlagged || (selectorParser.isCombinator(node) && ![' ', '+', '>', '~'].includes(node.value));
            const nested = Option.map(Option.liftPredicate(node, Selector.isPseudo(':is', ':not', ':where')), Selector.pseudoName);
            const required = isPlain ? Option.some(undefined) : Option.filter(nested, () => list !== undefined);
            return isForeign ? Option.none() : required;
        });
    return Selector.of(rule).ast.pipe(
        Option.flatMap(() => Option.all(features)),
        Option.map((names) => new Set(names.filter(Predicate.isString))),
    );
};

// --- [FUNCTIONS]

const functionBody = ({ nodes = [] }: AtRule, conditions: readonly AtRule[] = []): Option.Option<readonly { readonly decl: Declaration; readonly conditions: readonly AtRule[] }[]> =>
    Option.all(
        nodes
            .filter((child) => child.type !== 'comment')
            .map((child): ReturnType<typeof functionBody> => (child.type === 'decl' ? Option.some([{ decl: child, conditions }]) : Option.liftPredicate(child, Nodes.isAt('media', 'supports')).pipe(Option.flatMap((condition) => functionBody(condition, [...conditions, condition]))))),
    ).pipe(Option.map((rows) => rows.flat()));

const scopedKey = (nodes: Value['nodes'], names: ReadonlyMap<string, number>) =>
    Option.all(
        Value.collect(nodes, (part) => {
            const isOpaque = Value.isCustomCall(part) || Value.isCall('inherit', 'random', 'random-item', 'style')(part) || (isFunctionNode(part) && !isTokenCloseParen(part.endToken)) || Value.isIdent('inherit')(part);
            const reads = Value.isCall('var')(part) ? [Value.variable(part).target] : [];
            return isOpaque ? { emit: [Option.none()], recurse: false } : { emit: reads };
        }),
    ).pipe(Option.map((reads) => valueKey(nodes, new Map(reads.flatMap(({ name, span }) => Array.fromNullishOr(names.get(name)).map((slot) => [span.start, slot] as const))))));

const functionKey = (node: AtRule, signature: Option.Option.Value<ReturnType<typeof Stylesheet.signature>>) =>
    Option.gen(function* () {
        const body = yield* functionBody(node);
        const names = signature.parameters.map((parameter) => parameter.getName());
        const slots = (from: readonly string[]): ReadonlyMap<string, number> => new Map(Array.dedupe(from).map((name, slot) => [name, slot]));
        const scope = slots([...names, ...body.map(({ decl }) => decl).filter(Nodes.isCustom).map(Nodes.property)]);
        const parameters = yield* Option.all(
            signature.parameters.map((parameter) => {
                const initial = parameter.getDefaultValue();
                return Option.map(initial === null ? Option.some(undefined) : scopedKey(Value.parse(initial), slots(names)), (key) => [parameter.getParameterType(), key]);
            }),
        );
        const rows = yield* Option.all(
            body.map(({ decl, conditions }) => {
                const subject = scope.get(Nodes.property(decl)) ?? Nodes.property(decl);
                const isPlain = (subject === 'result' || typeof subject === 'number') && decl.important !== true && prefixOf(decl) === '';
                return Option.map(isPlain ? scopedKey(Value.of(decl).nodes, scope) : Option.none(), (key) => [subject, conditions.map((group) => [group.name.toLowerCase(), valueKey(Value.of(group).nodes)]), key]);
            }),
        );
        return rows.some(([subject]) => subject === 'result') ? [signature.getReturnType(), parameters, rows] : yield* Option.none();
    });

// --- [NO_REPEATED_VARIANT_RULES]

const variantOf = Match.fn((node: selectorParser.Node, _includeNthOfType: boolean) => node).pipe(
    Match.withReturnType<Option.Option<{ readonly wildcard: string; readonly variant: string | number }>>(),
    Match.when(selectorParser.isAttribute, ({ operator, value = '', qualifiedAttribute, insensitiveFlag, sensitiveFlag }) => {
        const flag = `${insensitiveFlag}${sensitiveFlag}`;
        const variant = insensitiveFlag === 'i' ? value.replaceAll(/[A-Z]/gv, (letter) => letter.toLowerCase()) : value;
        return operator === '=' && value !== '' ? Option.some({ wildcard: `[${qualifiedAttribute}=*${flag === '' ? '' : ` ${flag}`}]`, variant }) : Option.none();
    }),
    Match.when(selectorParser.isClassName, ({ value }) => {
        const split = value.lastIndexOf('--', value.length - 3);
        return split > 0 && /^[a-z][\w\-]*$/iv.test(value) ? Option.some({ wildcard: `.${value.slice(0, split)}--*`, variant: value.slice(split + 2) }) : Option.none();
    }),
    Match.when(selectorParser.isPseudo, (pseudo, _node, includeNthOfType) => {
        const name = Selector.pseudoName(pseudo);
        const isIndexed = selectorParser.isRoot(pseudo.parent?.parent) && (COUNTERS.has(name) || (includeNthOfType && [':nth-of-type', ':nth-last-of-type'].includes(name)));
        const [only, ...rest] = isIndexed ? Value.significant(Value.parse(pseudo.nodes.join(','))) : [];
        return rest.length === 0 && isTokenNode(only) && isTokenNumber(only.value) && only.value[4].type === NumberType.Integer && Number.isSafeInteger(only.value[4].value) && only.value[4].value > 0 ? Option.some({ wildcard: `${name}(*)`, variant: only.value[4].value }) : Option.none();
    }),
    Match.orElse(() => Option.none<never>()),
);

const shapeOf = (rule: Rule): string | undefined => {
    const declarations = Nodes.declarations(rule).filter((decl) => !Nodes.isCustom(decl));
    const display = Nodes.winner(declarations.filter((decl) => Nodes.property(decl) === 'display'));
    return declarations.length < 2 ? undefined : Formatter.formatJson([declarations.map((decl) => [Nodes.property(decl), decl.important === true]), display === undefined ? '' : Value.canonical(Value.of(display).nodes).toLowerCase()]);
};

// --- [INDEXED_VALUES]

const pointOf = (index: number, decl: Declaration): Option.Option<Point> => {
    const { parts } = Value.of(decl);
    const [only, ...others] = parts;
    const isDimension = others.length === 0 && isTokenNode(only) && isTokenDimension(only.value);
    const [part, ...rest] = Value.simplify(isDimension ? Value.parse(`calc(${only.toString()})`) : parts, { toCanonicalUnits: true });
    const token = rest.length === 0 && isTokenNode(part) && isTokenNumeric(part.value) ? part.value : undefined;
    const unit = token !== undefined && isTokenDimension(token) ? token[4].unit.toLowerCase() : '';
    return token === undefined ? Option.none() : Option.all({ index: BigDecimal.fromNumber(index), value: BigDecimal.fromNumber(token[4].value), unit: Option.some(isTokenPercentage(token) ? '%' : unit) });
};

const isNumeric = ({ parts }: Value): boolean => Value.collect(parts, (item) => ({ emit: isTokenNode(item) && isTokenNumeric(item.value) ? [item] : [], recurse: Value.isMath(item) })).length > 0;

const lineThrough = ([from, to, ...rest]: readonly Point[]) =>
    Option.all([Option.fromUndefinedOr(from), Option.fromUndefinedOr(to)]).pipe(
        Option.map(([start, next]) => ({ start, run: BigDecimal.subtract(next.index, start.index), rise: BigDecimal.subtract(next.value, start.value), points: [start, next, ...rest] })),
        Option.filter(({ start, run, rise, points }) =>
            points.every(({ unit, value, index }) => unit === start.unit && BigDecimal.equals(value.pipe(BigDecimal.subtract(start.value), BigDecimal.multiply(run)), index.pipe(BigDecimal.subtract(start.index), BigDecimal.multiply(rise)))),
        ),
    );

const formula = ({ start, run, rise }: Option.Option.Value<ReturnType<typeof lineThrough>>, operand: string): Option.Option<string> =>
    BigDecimal.divide(rise, run).pipe(
        Option.filter((slope) => BigDecimal.equals(BigDecimal.multiply(slope, run), rise)),
        Option.map((slope) => {
            const origin = BigDecimal.subtract(start.value, BigDecimal.multiply(slope, start.index));
            const term = start.unit === '' && BigDecimal.equals(slope, BigDecimal.fromBigInt(1n)) ? operand : `${BigDecimal.format(slope)}${start.unit} * ${operand}`;
            const offset = BigDecimal.isZero(origin) ? '' : ` ${BigDecimal.isNegative(origin) ? '-' : '+'} ${origin.pipe(BigDecimal.abs, BigDecimal.format)}${start.unit}`;
            const value = `${term}${offset}`;
            return value === operand && !operand.startsWith('(') ? value : `calc(${value})`;
        }),
    );

// --- [COMPOSITION] -------------------------------------------------------------------

const duplicates = [
    defineRule('no-duplicate-rule-bodies', {
        fixable: true,
        messages: {
            repeated: (selector: string) => `These declarations repeat "${selector}". Share the block while preserving each selector's specificity`,
            repeatedPrefix: (selector: string) => `This block starts with the declarations of "${selector}". Share that prefix and keep the overrides after it`,
            repeatedFunction: (name: string) => `This function repeats the implementation of "${name}". Share the computation while preserving argument bindings`,
        },
        options: {},
        check: ({ sheet, found }) => {
            const repeats = sheet.rules.toReversed().flatMap((node) => {
                const prior = node.prev();
                const prefix = prior?.type === 'rule' && prior.source?.input === node.source?.input && Nodes.isFlat(prior) ? Nodes.declarations(prior) : [];
                const body = prefix.length > 0 && Nodes.isFlat(node) ? Nodes.declarations(node) : [];
                const remaining = body.slice(prefix.length);
                const canShare = (previous: Rule): boolean =>
                    Equal.equals(declarationKeys(prefix), declarationKeys(body.slice(0, prefix.length))) &&
                    !remaining.some((decl) => Value.collect(Value.of(decl).nodes, (part) => ({ emit: Value.isIdent('revert-rule')(part) || Value.isCustomCall(part) ? [part] : [] })).length > 0) &&
                    Nodes.guards(node).every(Nodes.isAt('container', 'layer', 'media', 'scope', 'starting-style', 'supports')) &&
                    Selector.of(previous).canonical !== Selector.of(node).canonical &&
                    Option.exists(Option.all([selectorFeatures(previous), selectorFeatures(node)]), ([left, right]) => left.size === right.size && left.isSubsetOf(right));
                const merge = (previous: Rule): FixObject => ({
                    node: node.parent ?? node,
                    apply: () => {
                        previous.assign({ selectors: Array.dedupe([...previous.selectors, ...node.selectors]) });
                        previous.append(node.nodes.filter((child) => remaining.length === 0 && child.type === 'comment'));
                        (remaining.length === 0 ? [node] : body.slice(0, prefix.length)).forEach((repeat) => {
                            repeat.remove();
                        });
                    },
                });
                const isWritten = prior?.type === 'rule' && prior.raws.selector === undefined && node.raws.selector === undefined;
                return prior?.type === 'rule' && body.length > 0 && canShare(prior) ? [found(remaining.length === 0 ? 'repeated' : 'repeatedPrefix', { ...Selector.of(node).at(), ...(isWritten && { fix: merge(prior) }) }, prior.selector)] : [];
            });
            const functions = sheet.at('function').flatMap((node) => Array.fromOption(Stylesheet.signature(Value.of(node))).map((signature) => ({ name: signature.getName(), signature, node })));
            const implementations = [...Map.groupBy(functions, ({ name }) => name).values()]
                .filter(({ length }) => length === 1)
                .flat()
                .flatMap(({ name, node, signature }) => Array.fromOption(functionKey(node, signature)).map((key) => ({ name, node, key })));
            const copies = [...Map.groupBy(implementations, ({ key }) => Hash.hash(key)).values()].flatMap((group) =>
                group.flatMap(({ node, key }, index) => {
                    const earlier = group.slice(0, index).find((other) => other.node.parent === node.parent && other.node.source?.input === node.source?.input && Equal.equals(other.key, key));
                    return earlier === undefined ? [] : [found('repeatedFunction', { node, index: 0, endIndex: Value.of(node).offset + node.params.length }, earlier.name)];
                }),
            );
            return [...repeats, ...copies];
        },
    }),

    defineRule('no-repeated-if-expression', {
        messages: { rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} properties in one block. Reuse one custom property for the test and retain branch order and fallbacks` },
        options: { threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))) },
        check: ({ sheet, options, found }) => {
            const tests = sheet.calls('if').flatMap(({ value: { node }, call }) =>
                node.type === 'decl'
                    ? Array.takeWhile(Value.branches(call), ({ condition }) => Value.canonical(condition).toLowerCase() !== 'else').flatMap(({ condition: nodes }) => {
                          const property = Nodes.property(node);
                          const [test, ...rest] = Value.significant(nodes);
                          const condition = rest.length === 0 && Value.isCall('media', 'style', 'supports')(test) ? `${test.getName().toLowerCase()}(${Value.canonical(test.value)})` : Value.canonical(nodes);
                          const isCyclic = Value.reads(nodes, { kind: 'style', property: (read) => [read.name] }).includes(property);
                          return condition === '' || isCyclic ? [] : [{ condition, node, property }];
                      })
                    : [],
            );
            return [...Map.groupBy(tests, ({ node }) => node.parent).values()]
                .flatMap((block) => [...Map.groupBy(block, ({ condition }) => condition).values()])
                .flatMap((uses) => {
                    const count = new Set(uses.map(({ property }) => property)).size;
                    return count < options.threshold ? [] : uses.slice(0, 1).map(({ node, condition }) => found('rejected', node, count, condition));
                });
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
        check: ({ sheet, options, found }) => {
            const members = sheet.rules.filter((rule) => !Stylesheet.isWithinLayer(rule, options.tokenLayers)).flatMap((rule) => Selector.of(rule).families((node) => variantOf(node, options.includeNthOfType)));
            const families = [...Map.groupBy(members, ({ rule }) => rule.parent).values()].flatMap((siblings) => [...Map.groupBy(siblings, ({ family }) => family)]);

            const variants = families.flatMap(([family, group]) => {
                const named = group.filter(({ variant, ast }) => typeof variant === 'string' && !Selector.nodes(ast).some(Selector.isPseudo(...INTERACTIVE)));
                return [...Map.groupBy(named, ({ rule }) => shapeOf(rule))].flatMap(([shape, repeats]) => {
                    const count = shape === undefined ? 0 : new Set(repeats.map(({ variant }) => variant)).size;
                    return count < 2 ? [] : repeats.slice(0, 1).map(({ rule }) => found('attribute', rule, count, family));
                });
            });

            const indexed = families.flatMap(([family, group]) => {
                const assignments = group.flatMap(({ variant, rule, node, ast }) => {
                    const compound = Selector.compound(node);
                    const isSubject = ast.nodes.flatMap(({ nodes }) => nodes.slice(-1)).some((last) => compound.includes(last)) && compound.every((part) => !selectorParser.isPseudoElement(part) || Selector.isPseudo(...GENERATED, '::marker')(part));
                    const position = isSubject && selectorParser.isPseudo(node) ? COUNTERS.get(Selector.pseudoName(node)) : undefined;
                    return typeof variant === 'number'
                        ? Nodes.declarations(rule)
                              .map((decl) => ({ variant, rule, decl, position, point: pointOf(variant, decl) }))
                              .filter(({ decl, point }) => Option.isSome(point) || isNumeric(Value.of(decl)))
                        : [];
                });
                return [...Map.groupBy(assignments, ({ decl }) => `${Nodes.property(decl)}${decl.important === true ? '!' : ''}`).values()].flatMap((uses) => {
                    const count = new Set(uses.map(({ variant }) => variant)).size;
                    const values = new Set(uses.map(({ point, decl }) => Option.match(point, { onNone: () => Value.canonical(Value.of(decl).parts), onSome: ({ value, unit }) => `${BigDecimal.format(value)}${unit}` })));
                    return (count < options.minRun || values.size < 2 ? [] : uses.slice(0, 1)).flatMap(({ rule, decl, position }) => {
                        const property = Nodes.property(decl);
                        const isCounted = position !== undefined && count === uses.length && uses.every((use) => use.position === position);
                        const line = Option.flatMap(isCounted ? Option.all(uses.map(({ point }) => point)) : Option.none(), lineThrough);
                        const isRun = !Nodes.isCustom(decl) && uses.every((use, index) => use.rule.nodes.length === 1 && (index === 0 || use.rule.prev() === uses[index - 1]?.rule));
                        const fix = (isRun ? line : Option.none()).pipe(
                            Option.flatMap((held) => formula(held, position?.operand ?? '')),
                            Option.map(
                                (value): FixObject => ({
                                    node: rule.parent ?? rule,
                                    apply: () => {
                                        rule.assign({ selectors: uses.map((use) => use.rule.selector) });
                                        decl.assign({ value });
                                        uses.slice(1).forEach((use) => {
                                            use.rule.remove();
                                        });
                                    },
                                }),
                            ),
                            Option.getOrUndefined,
                        );
                        const hooks = Nodes.isCustom(decl) ? [] : [found('indexedHooks', rule, count, property, family)];
                        return Option.isNone(line) || position === undefined ? hooks : [found('siblingIndex', { node: rule, ...(fix && { fix }) }, count, property, family, position.counter)];
                    });
                });
            });
            return [...variants, ...indexed];
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { duplicates };
