import { type ColorData, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, parseListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenComma, isTokenDimension, isTokenIdent, isTokenNumeric, isTokenPercentage, isTokenString } from '@csstools/css-tokenizer';
import { type FunctionParameter, parseDashedFunctionArguments, parseFunctionParameters } from '@csstools/custom-function-parser';
import { isMediaFeatureBoolean, type MediaFeature } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Effect, Equal, Function, Number, Option, Result, Schema, Struct } from 'effect';
import type { Node } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { Patterns } from '#/patterns';

// --- [VALUES] --------------------------------------------------------------------------

const NATIVE = { hex: { flag: SyntaxFlag.Hex, rule: 'color-no-hex', enabled: true }, named: { flag: SyntaxFlag.NamedColor, rule: 'color-named', enabled: 'never' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Definition = Stylesheet['functions'][number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectReachable = (next: (name: string) => readonly string[], names: Iterable<string>, reached: ReadonlySet<string> = new Set()): ReadonlySet<string> => {
    const fresh = new Set([...names].flatMap(next)).difference(reached);
    return fresh.size === 0 ? reached : collectReachable(next, fresh, reached.union(fresh));
};

// --- [REGISTRATIONS]

const readRegistrations = Function.memoize((sheet: Stylesheet) =>
    sheet.at('property').flatMap((node) => {
        const prelude = Value.of(node);
        const declarations = Nodes.declarations(node);
        const [syntax, initial] = ['syntax', 'initial-value'].map((name) => {
            const winner = Nodes.winner(declarations, name);
            return winner && Value.of(winner);
        });
        const text = syntax?.nodes.flatMap((part) => Value.token(part, isTokenString)?.[4].value.trim() ?? [])[0];
        const parsed = node.nodes === undefined ? parseFunctionParameters([...prelude.nodes]) : false;
        const [parameter, ...others] = parsed === false ? [] : parsed;
        const block = { node, names: prelude.nodes.flatMap((part) => Value.dashed(part)?.name ?? []), type: text ?? '*', syntax: text === undefined ? undefined : syntax, initial: initial && { value: initial, nodes: initial.nodes } };
        const shorthand = parameter && { node, names: [parameter.getName()], type: parameter.getParameterType(), syntax: undefined, initial: parameter.colon === null ? undefined : { value: prelude, nodes: parseListOfComponentValues(parameter.defaultValue) } };
        return node.nodes === undefined ? Array.fromNullishOr(others.length === 0 ? shorthand : undefined) : [block];
    }),
);

const collectPropertyNames = Function.memoize((sheet: Stylesheet): ReadonlySet<string> => new Set([...sheet.declarations.filter((decl) => Nodes.isCustom(decl) && !Nodes.guards(decl).some(Nodes.isAt('function'))).map(Nodes.property), ...readRegistrations(sheet).flatMap(({ names }) => names)]));

const collectTypedNames = Function.memoize((sheet: Stylesheet): ReadonlySet<string> => new Set(readRegistrations(sheet).flatMap(({ names, type }) => (type === '*' || type === '' ? [] : names))));

// --- [NO_RAW_TOKEN_LITERALS]

const decodeTypes = Schema.decodeUnknownOption(Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]));

const isFlagged = (color: ColorData | false, kinds: readonly (keyof typeof NATIVE)[]): boolean => color !== false && kinds.some((kind) => color.syntaxFlags.has(NATIVE[kind].flag));

const shadowValues = (shadow: readonly ComponentValue[]) => {
    const lengths = shadow.filter((part) => Value.token(part, isTokenNumeric) !== undefined);
    const ring = lengths.length === 4 && lengths.slice(0, 3).every((part) => Value.token(part, isTokenNumeric)?.[4].value === 0);
    return ring ? shadow.filter((part) => part !== lengths.at(-1)) : shadow;
};

// --- [NO_REDUNDANT_REFERENCES]

const fallbackTemplates = Template.table([
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name))', replace: 'var(@custom-property-name)' },
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name, @declaration-value))', replace: 'var(@custom-property-name, @declaration-value)' },
]);

const findForwardTarget = ({ parts: [only, ...others] }: Value) => {
    const { target, fallback } = others.length === 0 && Value.isCall('var')(only) ? Value.variable(only) : { target: undefined, fallback: undefined };
    return fallback === undefined ? target : undefined;
};

const findForwards = ({ body, parameters }: Definition) => {
    const values = body.map(Value.of);
    const isDynamic = values.some(({ calls }) => calls.some((call) => Value.isCustomCall(call) || Value.isCall('style')(call) || (Value.isCall('var')(call) && Value.variable(call).target === undefined)));
    const uses = Map.groupBy(
        values.flatMap((value) => Value.reads(value.nodes).map((read) => ({ ...read, value }))),
        Struct.get('name'),
    );
    const assigned = Map.groupBy(body, Nodes.property);
    const isSource = (name: string): boolean => {
        const assignment = assigned.get(name);
        return assignment === undefined ? parameters.has(name) : assignment.length === 1 && !assignment.some((decl) => Value.of(decl).calls.some(Value.isCall('var')));
    };
    return (isDynamic ? [] : body.filter(Nodes.isCustom)).flatMap((decl) => {
        const name = Nodes.property(decl);
        const target = findForwardTarget(Value.of(decl));
        const reads = uses.get(name) ?? [];
        return target !== undefined && isSource(target.name) && assigned.get(name)?.length === 1 && reads.length > 0 && !parameters.has(name) ? [{ name, decl, target, reads }] : [];
    });
};

// --- [NO_UNKNOWN_REFERENCES]

const isMismatch = (lexer: Lexer, syntax: string, value: readonly ComponentValue[]): boolean => Value.significant(value).length > 0 && Value.mismatches(lexer, syntax, value) && lexer.matchProperty('all', Value.text(value)).error !== null;

const signatureOf = Function.memoize(({ name, node, body, results: [result, ...others], signature: { parameters } }: Definition) => {
    const source = result?.parent === node && others.length === 0 ? findForwardTarget(Value.of(result))?.name : undefined;
    const forwarded = source === undefined || body.some((decl) => Nodes.property(decl) === source) ? [] : parameters.flatMap((parameter, index) => (parameter.colon === null && parameter.getName() === source ? [{ index, parameter }] : []));
    return { name, forwarded, minimum: parameters.findLastIndex(({ colon }) => colon === null) + 1, maximum: parameters.length };
});

const collectCalls = Function.memoize(({ name, signature, body, parameters, locals }: Definition) => {
    const defaults = signature.parameters.flatMap(({ defaultValue }) => Value.within(parseListOfComponentValues(defaultValue))).filter(isFunctionNode);
    return [...defaults.map((call) => ({ caller: name, callee: call.getName(), scope: parameters })), ...body.flatMap((decl) => Value.of(decl).calls).map((call) => ({ caller: name, callee: call.getName(), scope: locals }))];
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const customProperties = [
    defineRule('no-raw-token-literals', {
        messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in ${prop.startsWith('--') ? 'custom property' : 'property'} "${prop}". Use a token` },
        options: {
            tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
            tokenUnits: Schema.Record(Schema.String, Patterns.to).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['color', 'easing-function']))),
            allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
            ignoreColorSyntaxes: Schema.Literals(Struct.keys(NATIVE)).pipe(Schema.Array, Schema.optionalKey),
        },
        check: ({ result, sheet, lexer, options: { tokenLayers, tokenUnits, types: defaultTypes, allowRelativeColors, ignoreColorSyntaxes }, report }) => {
            const settings = result.stylelint.config?.rules ?? {};
            const types = Option.match(decodeTypes(settings['value-type-custom-property-required-list']), { onNone: () => defaultTypes, onSome: ([names]) => names });
            const grammar = types.includes('color') ? lexer.getType('color-function')?.syntax : undefined;
            const colorFunctions = new Set(grammar?.type === 'Group' ? grammar.terms.flatMap((term) => (term.type === 'Type' ? [term.name.slice(0, -2)] : [])) : []);
            const ignoredKinds = ignoreColorSyntaxes ?? Struct.keys(NATIVE).filter((kind) => Equal.equals(settings[NATIVE[kind].rule], [NATIVE[kind].enabled]));
            const reportedKinds = Struct.keys(NATIVE).filter((kind) => !ignoredKinds.includes(kind));

            const units = new Map(Object.entries(tokenUnits));
            const isLiteral = (node: ComponentValue, text: string): boolean => {
                const { start, end } = Value.span(node);
                const isMissedByHost = ignoreColorSyntaxes === undefined && (Value.text([node]).includes('\\') || /[\[\]\{\}]/v.test(`${text[start - 1] ?? ''}${text[end] ?? ''}`));
                const isRawToken = types.includes('color') && isTokenNode(node) && isFlagged(Value.color(node), isMissedByHost ? Struct.keys(NATIVE) : reportedKinds);
                const isTyped = types.some((type) => type !== 'color' && (type !== 'easing-function' || Value.ident(node) === undefined) && Value.matches(lexer, type, [node]));
                const isRelative = isFunctionNode(node) && Value.isIdent('from')(Value.significant(node.value)[0]);
                const isRawColor = colorFunctions.has(Value.callee(node) ?? '') && (isRelative ? !allowRelativeColors : Value.matches(lexer, 'color-function', [node]));
                return isRawToken || isTyped || isRawColor;
            };
            return sheet.declarations
                .filter((decl) => (Nodes.isCustom(decl) || units.size > 0) && !Stylesheet.isWithinLayer(decl, tokenLayers) && !Nodes.guards(decl).some(Nodes.isAt('property')))
                .flatMap((decl) => {
                    const value = Value.of(decl);
                    const prop = Nodes.property(decl);
                    const custom = Nodes.isCustom(decl);
                    const scan = (nodes: readonly ComponentValue[], context?: string): readonly ComponentValue[] =>
                        nodes.flatMap((node) => {
                            const dimension = Value.token(node, isTokenDimension)?.[4];
                            const percentage = Value.token(node, isTokenPercentage)?.[4].value;
                            const unit = dimension?.unit.toLowerCase() ?? (percentage === undefined || percentage === 100 ? undefined : '%');
                            const matches = unit === undefined ? undefined : units.get(unit);
                            const guarded = matches !== undefined && (dimension?.value ?? percentage) !== 0 && (matches(prop) || (context !== undefined && matches(context)));
                            const substitution = Value.isCall('attr', 'env', 'if', 'url', 'var')(node);
                            const typed = custom && !substitution && !isSimpleBlockNode(node) && isLiteral(node, value.text);
                            const inner = (isFunctionNode(node) && !substitution) || isSimpleBlockNode(node) ? node.value : [];
                            const name = isFunctionNode(node) && !substitution && !Value.isMath(node) ? `${Value.callee(node)}()` : context;
                            return guarded || typed ? [node] : scan([...Value.alternatives(node).flat(), ...inner], name);
                        });
                    const nodes = prop === 'box-shadow' ? Value.split(value.nodes, isTokenComma).flatMap(shadowValues) : value.nodes;
                    return scan(nodes).map((node) => report('rejected', value.on(node), Value.text([node]), prop));
                });
        },
    }),

    defineRule('no-redundant-references', {
        fixable: true,
        messages: { repeatedFallback: (name: string) => `Fallback repeats the lookup of "${name}", keep one var()`, localForward: (name: string, target: string) => `Local custom property "${name}" forwards "${target}", read the source directly` },
        check: ({ sheet, lexer, report }) => [
            ...sheet.calls('var').flatMap(({ value, call }) =>
                Option.toArray(fallbackTemplates(value, call, lexer)).map(({ message, bindings, edits }) => {
                    const [fallback = call] = Value.significant(Value.variable(call).fallback ?? []);
                    return report(message, value.on(fallback, edits), Value.canonical(bindings.get('custom-property-name')?.nodes ?? []));
                }),
            ),
            ...sheet.functions
                .filter(({ node }) => Nodes.isFlat(node))
                .flatMap((definition) => findForwards(definition).map((forward) => ({ ...forward, node: definition.node })))
                .map(({ node, name, decl, target, reads }) => {
                    const value = Value.of(decl);
                    const text = value.text.slice(target.span.start, target.span.end);
                    const fix = {
                        node,
                        apply: () => {
                            reads.forEach((read) => {
                                read.value.edit([{ ...read.span, text }]);
                            });
                            decl.remove();
                        },
                    };
                    return report('localForward', { ...value.on([...value.parts]), fix: value.text.includes('/*') || decl.raws.between?.includes('/*') === true ? undefined : fix }, name, target.name);
                }),
        ],
    }),

    defineRule('no-shadow-root-at-property', {
        messages: { rejected: (property: string) => `Browsers ignore @property "${property}" in a shadow root's stylesheet. Register it in a stylesheet of the document` },
        options: { allowSharedSheets: Patterns },
        check: ({ sheet, options, report }) => {
            const file = sheet.root.source?.input.file;
            const isShared = (file !== undefined && options.allowSharedSheets(file)) || sheet.rules.some((rule) => Selector.of(rule).has(':root'));
            return (sheet.isShadow && !isShared ? sheet.at('property') : []).map((atRule) => report('rejected', atRule, Value.of(atRule).nodes.flatMap((part) => Value.dashed(part)?.name ?? [])[0] ?? atRule.params.trim()));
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
        check: ({ lexer, sheet, sheets, options, report }) => {
            const definitions = sheets.flatMap(({ functions }) => functions);
            const overloads = Map.groupBy(definitions.map(signatureOf), Struct.get('name'));
            const functions = new Map<Node, Definition>(definitions.map((definition) => [definition.node, definition]));
            const media = Map.groupBy(sheets.flatMap(Stylesheet.customMedia), ({ name }) => name);

            // --- [SCOPES]

            const callers = Map.groupBy(definitions.flatMap(collectCalls), ({ callee }) => callee);
            const collectVisibleNames = Function.memoize((definition: Definition): ReadonlySet<string> => {
                const reached = collectReachable((name) => (callers.get(name) ?? []).map(({ caller }) => caller), [definition.name]);
                return new Set([definition.name, ...reached].flatMap((name) => callers.get(name) ?? []).flatMap(({ scope }) => [...scope]));
            });
            const isLocal = (name: string, node: Value['node']): boolean => [node, ...Nodes.guards(node)].flatMap((ancestor) => functions.get(ancestor) ?? []).some((definition) => (definition.node === node ? definition.parameters : definition.locals).has(name) || collectVisibleNames(definition).has(name));

            // --- [REFUSALS]

            const checkMedia = (value: Value, features: readonly MediaFeature[]) =>
                features
                    .map((feature) => ({ name: feature.getName(), token: feature.getNameToken() }))
                    .filter(({ name }) => name.startsWith('--') && !options.ignoreCustomMedia(name) && !media.has(name))
                    .map(({ name, token }) => report('customMedia', value.at({ start: token[2], end: token[3] + 1 }), name));
            const checkProperties = (value: Value, reads: ReturnType<typeof Value.reads>) =>
                reads.filter(({ name, isGuarded }) => !isGuarded && !sheets.some((entry) => collectPropertyNames(entry).has(name)) && !options.ignoreCustomProperties(name) && !isLocal(name, value.node)).map(({ name, span }) => report('customProperty', value.at(span), name));
            const checkCall = (value: Value, call: FunctionNode) => {
                const name = call.getName();
                const refusal = Result.gen(function* () {
                    const candidates = yield* Result.fromNullishOr(overloads.get(name), () => report('function', value.on(call), name));
                    const args = yield* Result.liftPredicate(
                        parseDashedFunctionArguments(call.value),
                        (parsed) => parsed !== false,
                        () => report('functionArguments', value.on(call), name),
                    );
                    const arityMatches = yield* Result.liftPredicate(
                        candidates.filter((range) => Number.between(args.length, range)),
                        Array.isReadonlyArrayNonEmpty,
                        () => report('functionArity', value.on(call), name, args.length, Array.dedupe(candidates.map(({ minimum, maximum }) => (minimum === maximum ? `${minimum}` : `${minimum}..${maximum}`))).join(' or ')),
                    );
                    const typeMismatches = arityMatches.flatMap(({ forwarded }) =>
                        forwarded.flatMap(({ index, parameter }) =>
                            Array.fromNullishOr(args[index])
                                .filter((argument) => isMismatch(lexer, parameter.getParameterType(), argument))
                                .map((argument) => [argument, parameter] as const),
                        ),
                    );
                    const [first, ...others] = Array.dedupeWith(typeMismatches, ([, left], [, right]) => left.getName() === right.getName() && left.getParameterType() === right.getParameterType());
                    return yield* first === undefined || typeMismatches.length < arityMatches.length ? Result.void : Result.fail(others.length > 0 ? report('functionSignature', value.on(call), name) : report('functionArgumentType', value.on(first[0]), name, first[1].getName(), first[1].getParameterType()));
                });
                return Option.toArray(Result.getFailure(refusal));
            };
            const checkCalls = (value: Value, nodes: readonly ComponentValue[]) =>
                Value.within(nodes, Value.isCall('url'))
                    .filter(Value.isCustomCall)
                    .filter((call) => !options.ignoreFunctions(call.getName()))
                    .flatMap((call) => checkCall(value, call));

            // --- [DEFINITIONS]

            const checkDefault = ({ node, name }: Definition, parameter: FunctionParameter) => {
                const value = Value.of(node);
                const parsed = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue));
                const [nodes = []] = parsed === false ? [] : parsed;
                const mediaFeatures = Value.within(nodes)
                    .filter(Value.isCall('media'))
                    .flatMap((call) => Value.features(Value.media(call)));
                const syntax = parameter.getParameterType();
                return [...checkProperties(value, Value.reads(nodes)), ...checkCalls(value, nodes), ...checkMedia(value, mediaFeatures), ...(isMismatch(lexer, syntax, nodes) ? [report('functionDefaultType', value.on(parameter), name, parameter.getName(), syntax)] : [])];
            };
            const checkReturns = ({ name, signature, results }: Definition) => results.filter((decl) => isMismatch(lexer, signature.getReturnType(), Value.of(decl).nodes)).map((decl) => report('functionReturnType', Value.of(decl).at(), name, signature.getReturnType()));

            const effectiveDefinitions = new Map(
                (sheet.at('custom-media').length === 0 ? [] : [...media]).flatMap(([name, alternatives]) => {
                    const last = alternatives.at(-1);
                    const isCertain = Nodes.isRoot(last?.node.parent) && alternatives.every(({ node }) => node.parent === last.node.parent);
                    return isCertain && !options.ignoreCustomMedia(name) ? [[name, last] as const] : [];
                }),
            );
            const aliases = new Map<string, readonly string[]>();
            const readAliases = (name: string) => aliases.getOrInsertComputed(name, () => Value.features(effectiveDefinitions.get(name)?.queries ?? []).flatMap((feature) => (isMediaFeatureBoolean(feature.feature) ? [feature.getName()] : [])));
            const cycles = [...effectiveDefinitions.values()].filter(({ node, name }) => node.parent === sheet.root && collectReachable(readAliases, [name]).has(name));

            const referencingValues = sheet.declarations.filter(({ value }) => value.includes('--') || value.includes('\\')).map(Value.of);
            const containers = sheet.at('container').map(Value.of);
            return [
                ...referencingValues.flatMap((value) => [...checkProperties(value, Value.reads(value.nodes)), ...checkCalls(value, value.nodes)]),
                ...containers.flatMap((value) => [...checkProperties(value, Value.queries(value.nodes)), ...checkCalls(value, value.nodes)]),
                ...sheet.mediaFeatures.flatMap(({ value, feature }) => checkMedia(value, [feature])),
                ...sheet.functions.flatMap((definition) => [...definition.signature.parameters.flatMap((parameter) => checkDefault(definition, parameter)), ...checkReturns(definition)]),
                ...cycles.flatMap(({ name, node, token: nameToken }) => Array.fromNullishOr(nameToken).map((token) => report('customMediaCycle', Value.of(node).at({ start: token[2], end: token[3] + 1 }), name))),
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
        check: ({ sheet, sheets, lexer, options, report }) => {
            const isReserved = (type: string): boolean =>
                Value.parse(type).some((term) => {
                    const ident = Value.token(term, isTokenIdent)?.[4].value ?? '';
                    return /^[\-a-z]+$/iv.test(ident) && (lexer.matchType('custom-ident', ident).error?.name === 'SyntaxMatchError' || lexer.matchProperty('all', ident).error === null);
                });
            const checkRegistration = ({ node, names: [name], type, syntax, initial }: ReturnType<typeof readRegistrations>[number]) => {
                const reserved = isReserved(type);
                const isMalformed = syntax !== undefined && lexer.matchType('type()', `type(${type})`).error !== null;
                const { value, nodes } = reserved || isMalformed || initial === undefined ? { value: Value.of(node), nodes: [] } : initial;
                const dependentParts = Value.within(nodes, (part) => !isFunctionNode(part) || Value.isCall('var')(part)).filter((part) => {
                    const isRelative = type !== '*' && /^(?:r?(?:cap|ch|em|ex|ic|lh)|cq(?:[bhiw]|max|min))$/iv.test(Value.token(part, isTokenDimension)?.[4].unit ?? '');
                    return isRelative || (Value.isCall('var')(part) && value.node === node);
                });
                const isMismatched = initial !== undefined && !reserved && !isMalformed && dependentParts.length === 0 && Value.mismatches(lexer, type, nodes);
                const site = nodes.length === 0 ? value.at({ start: value.text.length, end: value.text.length }) : value.on([...nodes]);
                return name === undefined
                    ? []
                    : [...(reserved && syntax !== undefined ? [report('invalidSyntax', syntax.at(), name, type)] : []), ...(isMismatched ? [report('mismatchedInitialValue', site, name, type)] : []), ...dependentParts.map((part) => report('dependentInitialValue', value.on(part), Value.text([part]), name))];
            };
            const untypedReads = sheet.transitions
                .flatMap(({ value, tokens, isDiscrete }) => (isDiscrete ? [] : tokens.flatMap((token) => Value.dashed(token) ?? [])).map((read) => ({ ...read, value })))
                .filter(({ name }) => !options.registeredProperties(name) && !sheets.some((entry) => collectTypedNames(entry).has(name)));
            return [...readRegistrations(sheet).flatMap(checkRegistration), ...untypedReads.map(({ name, span, value }) => report('untyped', value.at(span), name, Nodes.isDeclaration(value.node) ? value.node.prop : value.node.name))];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { customProperties };
