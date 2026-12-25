import type { Lexer } from 'css-tree';
import { type ColorData, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent } from '@csstools/css-tokenizer';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { isMediaFeatureBoolean, type MediaFeature } from '@csstools/media-query-list-parser';
import { Array, Effect, Function, Graph, HashSet, Match, Number, Option, Record, Schema, Struct } from 'effect';
import type { AtRule } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { Patterns } from '#/patterns';

// --- [VALUES] ------------------------------------------------------------------------

const COLOR = 'color';
const EASING = 'easing-function';
const NATIVE = { hex: ['color-no-hex', true], named: ['color-named', 'never'] } as const;
const SYNTAXES = {
    combinator: [SyntaxFlag.ColorMix, SyntaxFlag.ColorMixVariadic, SyntaxFlag.ContrastColor],
    relative: [SyntaxFlag.RelativeColorSyntax, SyntaxFlag.RelativeAlphaSyntax],
    hex: [SyntaxFlag.Hex],
    named: [SyntaxFlag.NamedColor],
    keyword: [SyntaxFlag.ColorKeyword],
} as const;

// --- [TYPES] -------------------------------------------------------------------------

type Kind = keyof typeof SYNTAXES | 'literal';

// --- [OPERATIONS] --------------------------------------------------------------------

// --- [NO_RAW_TOKEN_LITERALS]

const decodeTypes = Schema.decodeUnknownOption(Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]));

const colorKind = ({ syntaxFlags }: ColorData): Kind => Record.keys(SYNTAXES).find((kind) => SYNTAXES[kind].some((flag) => syntaxFlags.has(flag))) ?? 'literal';

const written = (node: ComponentValue): readonly (readonly ComponentValue[])[] => {
    const inner = isFunctionNode(node) || isSimpleBlockNode(node) ? [node.value] : [];
    const branches = Value.isCall('if')(node) ? Value.branches(node).map(({ value }) => value) : inner;
    const fallbacks = Value.isCall('attr', 'env', 'var')(node) ? Value.args(node).slice(1) : branches;
    return Value.isCall('url')(node) ? [] : fallbacks;
};

// --- [NO_REDUNDANT_REFERENCES]

const repeated = Template.table([
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name))', replace: 'var(@custom-property-name)' },
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name, @declaration-value))', replace: 'var(@custom-property-name, @declaration-value)' },
]);

const forwarded = ([part, ...rest]: readonly ComponentValue[]) => {
    const { target, fallback } = rest.length === 0 && Value.isCall('var')(part) ? Value.variable(part) : { target: Option.none(), fallback: undefined };
    return fallback === undefined ? target : Option.none();
};

// --- [NO_UNKNOWN_REFERENCES]

const mayReference = (text: string): boolean => text.includes('--') || text.includes('\\');

const isMismatch = (lexer: Lexer, syntax: string, value: readonly ComponentValue[]): boolean => Value.significant(value).length > 0 && Value.mismatches(lexer, syntax, value) && lexer.matchProperty('all', stringify([[...value]])).error !== null;

const linked = <A>(entries: readonly { readonly name: string; readonly edges: readonly (readonly [target: string, data: A])[] }[]): { readonly graph: Graph.DirectedGraph<string, A>; readonly indices: ReadonlyMap<string, number> } => {
    const indices = new Map([...new Set(entries.map(({ name }) => name))].map((name, index) => [name, index]));
    const graph = Graph.directed<string, A>((mutable) => {
        indices.forEach((_, name) => {
            Graph.addNode(mutable, name);
        });
        entries.forEach(({ name, edges }) => {
            edges.forEach(([target, data]) => {
                Array.fromNullishOr(indices.get(target)).forEach((index) => {
                    Graph.addEdge(mutable, indices.get(name) ?? index, index, data);
                });
            });
        });
    });
    return { graph, indices };
};

// --- [FUNCTIONS]

const define = (sheet: Stylesheet) => {
    const functions = sheet.at('function');
    const bodies = Map.groupBy(functions.length === 0 ? [] : sheet.properties.flatMap(([, declarations]) => declarations), (decl) => Option.getOrUndefined(Stylesheet.enclosingFunction(decl)));
    return functions.flatMap((node) =>
        Array.fromOption(Stylesheet.signature(Value.of(node))).map((signature) => {
            const body = bodies.get(node) ?? [];
            const parameters = new Set(signature.parameters.map((parameter) => parameter.getName()));
            const assigned = new Set(body.filter(Nodes.isCustom).map(Nodes.property));
            const [result, ...results] = body.filter((decl) => Nodes.property(decl) === 'result');
            const [only, ...rest] = result === undefined || result.parent !== node || results.length > 0 ? [] : Value.of(result).parts;
            const lookup = rest.length === 0 && Value.isCall('var')(only) ? Value.variable(only) : undefined;
            const passed = lookup?.fallback === undefined ? Option.getOrUndefined(lookup?.target ?? Option.none())?.name : undefined;
            return { node, name: signature.getName(), signature, body, parameters, locals: parameters.union(assigned), required: passed === undefined || assigned.has(passed) ? undefined : passed };
        }),
    );
};

// --- [COMPOSITION] -------------------------------------------------------------------

const customProperties = [
    defineRule('no-raw-token-literals', {
        messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
        options: {
            tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
            types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([COLOR, EASING]))),
            allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
            ignoreColorSyntaxes: Schema.Literals(Struct.keys(NATIVE)).pipe(Schema.Array, Schema.optionalKey),
        },
        check: ({ result, sheet, lexer, options: { tokenLayers, types: configured, allowRelativeColors, ignoreColorSyntaxes }, found }) => {
            const settings = result.stylelint.config?.rules ?? {};
            const types = Option.match(decodeTypes(settings['value-type-custom-property-required-list']), { onNone: () => configured, onSome: ([names]) => names });
            const colors = types.includes(COLOR);
            const grammar = lexer.getType('color-function')?.syntax;
            const colorFunctions = new Set(grammar?.type === 'Group' ? grammar.terms.flatMap((term) => (term.type === 'Type' ? [term.name.slice(0, -2)] : [])) : []);
            const ignored: readonly Kind[] =
                ignoreColorSyntaxes ??
                Struct.keys(NATIVE).filter((kind) => {
                    const [rule, enabled] = NATIVE[kind];
                    const setting: unknown = settings[rule];
                    return Array.isArray(setting) && setting.length === 1 && setting[0] === enabled;
                });
            const literals = (nodes: readonly ComponentValue[], text: string): readonly ComponentValue[] =>
                nodes.flatMap((node) => {
                    const { start, end } = Value.span(node);
                    const kind = colors && !isSimpleBlockNode(node) ? Option.getOrUndefined(Option.map(Value.color(node), colorKind)) : undefined;
                    const isTyped = types.some((type) => type !== COLOR && (type !== EASING || Option.isNone(Value.ident(node))) && Value.matches(lexer, type, [node]));
                    const isMissedByHost = ignoreColorSyntaxes === undefined && (node.toString().includes('\\') || /[\[\]\{\}]/v.test(`${text[start - 1] ?? ''}${text[end] ?? ''}`));
                    const isRawToken = isTokenNode(node) && (isTyped || (kind !== undefined && kind !== 'keyword' && (isMissedByHost || !ignored.includes(kind))));
                    const isColorCall = colors && colorFunctions.has(Value.callee(node) ?? '');
                    const isRelative = kind === 'relative' || (isColorCall && isFunctionNode(node) && Value.isIdent('from')(Value.significant(node.value)[0]));
                    const isRawColor = kind === 'literal' || (isRelative ? !allowRelativeColors : isColorCall && Value.matches(lexer, 'color-function', [node]));
                    const isRawCall = isFunctionNode(node) && !Value.isCall('attr', 'env', 'if', 'url', 'var')(node) && (isTyped || isRawColor);
                    return isRawToken || isRawCall ? [node] : written(node).flatMap((parts) => literals(parts, text));
                });
            return sheet.customProperties
                .filter((decl) => !Stylesheet.isWithinLayer(decl, tokenLayers))
                .map(Value.of)
                .flatMap((value) => literals(value.nodes, value.text).map((node) => found('rejected', value.on(node), node.toString(), value.node.type === 'decl' ? value.node.prop : '')));
        },
    }),

    defineRule('no-redundant-references', {
        fixable: true,
        messages: { repeatedFallback: (name: string) => `Fallback repeats the lookup of "${name}", keep one var()`, localForward: (name: string, target: string) => `Local custom property "${name}" forwards "${target}", read the source directly` },
        options: {},
        check: ({ sheet, lexer, found }) => [
            ...sheet.calls('var').flatMap(({ value, call }) =>
                Array.fromOption(repeated(value, call, lexer)).map(({ message, bindings, edits }) => {
                    const [fallback = call] = Value.significant(Value.variable(call).fallback ?? []);
                    return found(message, value.on(fallback, edits), Value.canonical(bindings.get('custom-property-name')?.nodes ?? []));
                }),
            ),
            ...sheet
                .at('function')
                .filter(Nodes.isFlat)
                .flatMap((node) => {
                    const values = Nodes.declarations(node).map(Value.of);
                    const parameters = new Set(Array.fromOption(Stylesheet.signature(Value.of(node))).flatMap((signature) => signature.parameters.map((parameter) => parameter.getName())));
                    const calls = values.flatMap((value) => value.calls.map((call) => ({ value, call })));
                    const lookups = calls.flatMap(({ value, call }) => (Value.isCall('var')(call) ? [{ value, target: Value.variable(call).target }] : []));
                    const isDynamic = calls.some(({ call }) => Value.isCustomCall(call) || Value.isCall('style')(call)) || lookups.some(({ target }) => Option.isNone(target));
                    const reads = Map.groupBy(
                        lookups.flatMap(({ value, target }) => Array.fromOption(target).map((read) => ({ ...read, value }))),
                        ({ name }) => name,
                    );
                    const locals = Map.groupBy(isDynamic ? [] : Nodes.declarations(node).filter(Nodes.isCustom), Nodes.property);
                    const isSource = (name: string): boolean => {
                        const [decl, ...others] = locals.get(name) ?? [];
                        return decl === undefined ? parameters.has(name) : others.length === 0 && !Value.of(decl).calls.some(Value.isCall('var'));
                    };
                    return [...locals]
                        .filter(([name, declarations]) => declarations.length === 1 && !parameters.has(name) && reads.has(name))
                        .flatMap(([name, declarations]) =>
                            declarations.flatMap((decl) => {
                                const value = Value.of(decl);
                                return Array.fromOption(forwarded(value.parts))
                                    .filter((target) => isSource(target.name))
                                    .map((target) => {
                                        const text = value.text.slice(target.span.start, target.span.end);
                                        const fix = {
                                            node,
                                            apply: () => {
                                                reads.get(name)?.forEach((use) => {
                                                    use.value.edit([{ ...use.span, text }]);
                                                });
                                                decl.remove();
                                            },
                                        };
                                        return found('localForward', { ...value.on([...value.parts]), fix }, name, target.name);
                                    });
                            }),
                        );
                }),
        ],
    }),

    defineRule('no-shadow-root-at-property', {
        messages: { rejected: (property: string) => `Browsers ignore @property "${property}" in a shadow root's stylesheet. Register it in a stylesheet of the document` },
        options: { allowSharedSheets: Patterns },
        check: ({ sheet, options, found }) => {
            const file = sheet.root.source?.input.file;
            const isShared = (file !== undefined && options.allowSharedSheets(file)) || sheet.rules.some((rule) => Selector.of(rule).has(':root'));
            return (sheet.isShadow && !isShared ? sheet.at('property') : []).map((atRule) => {
                const { name } = Array.findFirst(Value.of(atRule).nodes, Value.dashed).pipe(Option.getOrElse(() => ({ name: atRule.params.trim() })));
                return found('rejected', atRule, name);
            });
        },
    }),

    defineRule('no-unknown-references', {
        messages: {
            customProperty: (prop: string) => `Unexpected unknown custom property "${prop}"`,
            customMedia: (name: string) => `Unexpected unknown custom media query "${name}"`,
            customMediaCycle: (name: string) => `Custom media query "${name}" participates in a circular definition`,
            function: (name: string) => `Unexpected unknown custom function "${name}()"`,
            functionArity: (name: string, actual: number, expected: string) => `Custom function "${name}()" expects ${expected} argument(s), received ${actual}`,
            functionArguments: (name: string) => `Custom function "${name}()" has malformed arguments`,
            functionArgumentType: (name: string, parameter: string, syntax: string) => `Argument "${parameter}" in "${name}()" does not match "${syntax}"`,
            functionSignature: (name: string) => `Arguments in "${name}()" match none of its declared signatures`,
            functionDefaultType: (name: string, parameter: string, syntax: string) => `Default for "${parameter}" in "${name}()" does not match "${syntax}"`,
            functionReturnType: (name: string, syntax: string) => `Result of "${name}()" does not match "${syntax}"`,
        },
        options: { ignoreCustomProperties: Patterns, ignoreCustomMedia: Patterns, ignoreFunctions: Patterns },
        check: ({ lexer, sheet, references, registry, options, found }) => {
            const sheets = [sheet, ...references];

            // --- [CUSTOM_FUNCTIONS]

            const definitions = sheets.flatMap(define);
            const byNode = new Map(definitions.map((definition) => [definition.node, definition]));
            const functions = Map.groupBy(definitions, ({ name }) => name);
            const callers = linked(
                definitions.map(({ name, signature, body, parameters, locals }) => ({
                    name,
                    edges: [
                        ...signature.parameters.flatMap((parameter) => Value.calls(parseListOfComponentValues(parameter.defaultValue)).map((call) => [call.getName(), parameters] as const)),
                        ...body.filter(({ value }) => mayReference(value)).flatMap((decl) => Value.of(decl).calls.map((call) => [call.getName(), locals] as const)),
                    ],
                })),
            );
            const inherited = Function.memoize(({ name }: ReturnType<typeof define>[number]): ReadonlySet<string> => {
                const reached = callers.graph.pipe(Graph.dfs({ start: Array.fromNullishOr(callers.indices.get(name)), direction: 'incoming' }), Graph.indices, Iterator.from);
                const scopes = reached.flatMap((index) => callers.graph.pipe(Graph.incomingEdges(index))).flatMap((edge) => callers.graph.pipe(Graph.getEdge(edge), Array.fromOption));
                return new Set(scopes.flatMap(({ data }) => [...data]));
            });
            const checkCall = (value: Value, call: FunctionNode): readonly ReturnType<typeof found>[] => {
                const name = call.getName();
                const args = parseDashedFunctionArguments(call.value) || undefined;
                const ranges = (functions.get(name) ?? []).map(({ signature: { parameters }, required }) => ({ parameters, required, minimum: parameters.findLastIndex(({ colon }) => colon === null) + 1, maximum: parameters.length }));
                const candidates = ranges.filter((range) => args !== undefined && Number.between(args.length, range));
                const rejected = candidates.map(({ parameters, required }) =>
                    Array.zip(args ?? [], parameters)
                        .filter(([argument, parameter]) => required === parameter.getName() && parameter.colon === null && isMismatch(lexer, parameter.getParameterType(), argument))
                        .map(([argument, parameter]) => ({ parameter: parameter.getName(), syntax: parameter.getParameterType(), argument })),
                );
                const distinct = Array.dedupeWith(rejected.flat(), (left, right) => left.parameter === right.parameter && left.syntax === right.syntax);
                const expected = Array.dedupe(ranges.map(({ minimum, maximum }) => (minimum === maximum ? String(minimum) : `${minimum}..${maximum}`))).join(' or ');
                return Match.value({ isKnown: ranges.length > 0, isParsed: args !== undefined, isAccepted: candidates.length > 0, isTyped: rejected.some(Array.isArrayEmpty) }).pipe(
                    Match.when({ isKnown: false }, () => [found('function', value.on(call), name)]),
                    Match.when({ isParsed: false }, () => [found('functionArguments', value.on(call), name)]),
                    Match.when({ isAccepted: false }, () => [found('functionArity', value.on(call), name, args?.length ?? 0, expected)]),
                    Match.when({ isTyped: true }, () => []),
                    Match.orElse(() => (distinct.length > 1 ? [found('functionSignature', value.on(call), name)] : distinct.map(({ parameter, syntax, argument }) => found('functionArgumentType', value.on(argument), name, parameter, syntax)))),
                );
            };

            // --- [CUSTOM_PROPERTIES]

            const checkMedia = (value: Value, feature: MediaFeature) => {
                const name = feature.getName();
                const { 2: start, 3: end } = feature.getNameToken();
                return name.startsWith('--') && !HashSet.has(registry.customMedia, name) && !options.ignoreCustomMedia(name) ? [found('customMedia', value.at({ start, end: end + 1 }), name)] : [];
            };
            const checkReads = (value: Value, kind: 'var' | 'style', nodes = value.nodes): readonly ReturnType<typeof found>[] => {
                const owner = Nodes.isAt('function')(value.node) ? value.node : Option.getOrUndefined(Stylesheet.enclosingFunction(value.node));
                const definition = owner && byNode.get(owner);
                const scope = owner === value.node ? definition?.parameters : definition?.locals;
                const isKnown = (name: string): boolean => HashSet.has(registry.customProperties, name) || options.ignoreCustomProperties(name) || scope?.has(name) === true || (definition !== undefined && inherited(definition).has(name));
                return Value.reads(nodes, {
                    kind,
                    property: ({ name, span }) => (isKnown(name) ? [] : [found('customProperty', value.at(span), name)]),
                    call: (call) => {
                        const queried = value.node === owner && Value.isCall('media')(call) ? Value.media(call) : [];
                        return Value.isCustomCall(call) && !options.ignoreFunctions(call.getName()) ? checkCall(value, call) : queried.flatMap((feature) => checkMedia(value, feature));
                    },
                });
            };
            const checkReturn = (decl: Value['node']) => {
                const signature = Array.fromOption(Stylesheet.enclosingFunction(decl)).flatMap((owner) => Array.fromNullishOr(byNode.get(owner)?.signature));
                return signature.filter((declared) => isMismatch(lexer, declared.getReturnType(), Value.of(decl).nodes)).map((declared) => found('functionReturnType', Value.of(decl).at(), declared.getName(), declared.getReturnType()));
            };
            const checkDefaults = ({ node, name, signature }: (typeof definitions)[number]) =>
                signature.parameters.flatMap((parameter) => {
                    const [nodes = []] = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue)) || [];
                    const syntax = parameter.getParameterType();
                    return [...checkReads(Value.of(node), 'var', nodes), ...(isMismatch(lexer, syntax, nodes) ? [found('functionDefaultType', Value.of(node).on(parameter), name, parameter.getName(), syntax)] : [])];
                });

            // --- [CUSTOM_MEDIA]

            const media = Map.groupBy(
                (sheet.at('custom-media').length === 0 ? [] : sheets).flatMap((source) => source.at('custom-media').flatMap((node) => Array.fromOption(Stylesheet.customMedia(Value.of(node))).map((definition) => ({ node, definition })))),
                ({ definition }) => definition.getName(),
            );
            const queries = [...media].flatMap(([name, alternatives]) => {
                const last = alternatives.at(-1);
                return last?.node.parent?.type === 'root' && !options.ignoreCustomMedia(name) && alternatives.every(({ node }) => node.parent === last.node.parent) ? [{ name, ...last }] : [];
            });
            const { graph } = linked(
                queries.map(({ name, definition }) => ({
                    name,
                    edges: Value.media(definition)
                        .filter(({ feature }) => isMediaFeatureBoolean(feature))
                        .map((feature) => [feature.getName(), undefined] as const),
                })),
            );
            const cyclic = new Set(Graph.stronglyConnectedComponents(graph).flatMap((component) => (component.length > 1 || component.some((index) => Graph.hasEdge(graph, index, index)) ? component : [])));
            const cycles = queries.filter(({ node }, index) => node.parent === sheet.root && cyclic.has(index));

            return [
                ...sheet.properties.flatMap(([, declarations]) => declarations.filter(({ value }) => mayReference(value)).flatMap((decl) => checkReads(Value.of(decl), 'var'))),
                ...sheet
                    .at('container')
                    .filter(({ params }) => mayReference(params))
                    .flatMap((node) => checkReads(Value.of(node), 'style')),
                ...sheet.mediaFeatures.flatMap(({ value, feature }) => checkMedia(value, feature)),
                ...sheet.declared('result').flatMap(checkReturn),
                ...definitions.filter(({ node }) => node.root() === sheet.root).flatMap(checkDefaults),
                ...cycles.flatMap(({ name, node, definition }) => Array.fromNullishOr(definition.getNameToken()).map(({ 2: start, 3: end }) => found('customMediaCycle', Value.of(node).at({ start, end: end + 1 }), name))),
            ];
        },
    }),

    defineRule('require-typed-property', {
        messages: {
            untyped: (prop: string, context: string) => `Use an interpolable @property or allow-discrete to transition "${prop}" in ${context}`,
            dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
            invalidSyntax: (prop: string, syntax: string) => `Invalid @property "${prop}" syntax "${syntax}"`,
            mismatchedInitialValue: (prop: string, syntax: string) => `Initial value of @property "${prop}" does not match "${syntax}"`,
        },
        options: { registeredProperties: Patterns },
        check: ({ sheet, registry, lexer, options, found }) => {
            const isReserved = (type: string): boolean =>
                Value.parse(type).some((term) => {
                    const ident = isTokenNode(term) && isTokenIdent(term.value) ? term.value[4].value : '';
                    return /^[\-a-z]+$/iv.test(ident) && (lexer.matchType('custom-ident', ident).error?.name === 'SyntaxMatchError' || lexer.matchProperty('all', ident).error === null);
                });
            const register = (property: AtRule) =>
                Array.fromOption(Stylesheet.registration(property)).flatMap(({ names: [name], initialValue, syntax }) => {
                    const type = syntax?.text ?? '*';
                    const reserved = isReserved(type);
                    const isMalformed = syntax?.value !== undefined && lexer.matchType('type()', `type(${type})`).error !== null;
                    const { value = Value.of(property), nodes = [] } = reserved || isMalformed ? {} : (initialValue ?? {});
                    const dependent = Value.collect(nodes, (item) => {
                        const isVariable = Value.isCall('var')(item);
                        const isRelative = type !== '*' && isTokenNode(item) && isTokenDimension(item.value) && /^(?:r?(?:cap|ch|em|ex|ic|lh)|cq(?:[bhiw]|max|min))$/iv.test(item.value[4].unit);
                        return { emit: isRelative || (isVariable && value.node === property) ? [item] : [], recurse: !isVariable && isFunctionNode(item) };
                    });
                    const isMismatched = initialValue !== undefined && !reserved && !isMalformed && dependent.length === 0 && Value.mismatches(lexer, type, nodes);
                    const site = nodes.length === 0 ? value.at({ start: value.text.length, end: value.text.length }) : value.on([...nodes]);
                    return name === undefined
                        ? []
                        : [
                              ...(reserved && syntax?.value !== undefined ? [found('invalidSyntax', syntax.value.at(), name, type)] : []),
                              ...(isMismatched ? [found('mismatchedInitialValue', site, name, type)] : []),
                              ...dependent.map((part) => found('dependentInitialValue', value.on(part), part.toString(), name)),
                          ];
                });
            const blocks = new Set(sheet.declared('transition', 'transition-property').flatMap(({ parent }) => Array.fromNullishOr(parent)));
            const untyped = [...blocks]
                .flatMap((block) => Stylesheet.transitions(Nodes.declarations(block)))
                .flatMap(({ value, tokens, isDiscrete }) => (isDiscrete ? [] : Array.getSomes(tokens.map(Value.dashed)).map((read) => ({ ...read, value }))))
                .filter(({ name }) => !options.registeredProperties(name) && !HashSet.has(registry.typedProperties, name));
            return [...sheet.at('property').flatMap(register), ...untyped.map(({ name, span, value }) => found('untyped', value.at(span), name, value.node.type === 'decl' ? value.node.prop : value.node.name))];
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { customProperties };
