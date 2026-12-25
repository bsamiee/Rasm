import { type ColorData, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, parseListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent, isTokenString } from '@csstools/css-tokenizer';
import { type FunctionParameter, parseDashedFunctionArguments, parseFunctionParameters } from '@csstools/custom-function-parser';
import { isMediaFeatureBoolean, type MediaFeature } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Effect, Equal, Function, Number, Option, Result, Schema, Struct } from 'effect';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { groups } from '#/groups';
import { Patterns } from '#/patterns';

// --- [VALUES] --------------------------------------------------------------------------

const NATIVE = { hex: { flag: SyntaxFlag.Hex, rule: 'color-no-hex', enabled: true }, named: { flag: SyntaxFlag.NamedColor, rule: 'color-named', enabled: 'never' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Definition = Stylesheet['functions'][number];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGISTRATIONS]

const registrations = Function.memoize((sheet: Stylesheet) =>
    sheet.at('property').flatMap((node) => {
        const prelude = Value.of(node);
        const [syntax, initial] = ['syntax', 'initial-value'].map((name) => Nodes.winner(Nodes.declarations(node), name)).map((decl) => decl && Value.of(decl));
        const text = syntax?.nodes.flatMap((part) => Value.token(part, isTokenString)?.[4].value.trim() ?? [])[0];
        const parsed = node.nodes === undefined ? parseFunctionParameters([...prelude.nodes]) : false;
        const [parameter, ...others] = parsed === false ? [] : parsed;
        const block = { node, names: prelude.nodes.flatMap((part) => Value.dashed(part)?.name ?? []), type: text ?? '*', syntax: text === undefined ? undefined : syntax, initial: initial && { value: initial, nodes: initial.nodes } };
        const shorthand = parameter && { node, names: [parameter.getName()], type: parameter.getParameterType(), syntax: undefined, initial: parameter.colon === null ? undefined : { value: prelude, nodes: parseListOfComponentValues(parameter.defaultValue) } };
        return node.nodes === undefined ? Array.fromNullishOr(others.length === 0 ? shorthand : undefined) : [block];
    }),
);

const known = Function.memoize((sheet: Stylesheet): ReadonlySet<string> => new Set([...sheet.declarations.filter((decl) => Nodes.isCustom(decl) && !Nodes.guards(decl).some(Nodes.isAt('function'))).map(Nodes.property), ...registrations(sheet).flatMap(({ names }) => names)]));

const media = Function.memoize((sheet: Stylesheet) =>
    sheet.at('custom-media').flatMap((node) => {
        const definition = Stylesheet.customMedia(Value.of(node));
        return definition === false ? [] : [{ node, name: definition.getName(), definition }];
    }),
);

// --- [NO_RAW_TOKEN_LITERALS]

const decodeTypes = Schema.decodeUnknownOption(Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]));

const isFlagged = (color: ColorData | false, kinds: readonly (keyof typeof NATIVE)[]): boolean => color !== false && kinds.some((kind) => color.syntaxFlags.has(NATIVE[kind].flag));

// --- [NO_REDUNDANT_REFERENCES]

const repeated = Template.table([
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name))', replace: 'var(@custom-property-name)' },
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name, @declaration-value))', replace: 'var(@custom-property-name, @declaration-value)' },
]);

const forwarded = ({ parts: [only, ...others] }: Value) => {
    const { target, fallback } = others.length === 0 && Value.isCall('var')(only) ? Value.variable(only) : { target: undefined, fallback: undefined };
    return fallback === undefined ? target : undefined;
};

const forwards = ({ body, parameters }: Definition) => {
    const values = body.map(Value.of);
    const isDynamic = values.some(({ calls }) => calls.some((call) => Value.isCustomCall(call) || Value.isCall('style')(call) || (Value.isCall('var')(call) && Value.variable(call).target === undefined)));
    const uses = values.flatMap((value) => Value.reads(value.nodes).map((read) => ({ ...read, value })));
    const assigned = (name: string) => body.filter((decl) => Nodes.property(decl) === name);
    const isSource = (name: string): boolean => (assigned(name).length === 0 ? parameters.has(name) : assigned(name).length === 1 && !assigned(name).some((decl) => Value.of(decl).calls.some(Value.isCall('var'))));
    return (isDynamic ? [] : body.filter(Nodes.isCustom)).flatMap((decl) => {
        const name = Nodes.property(decl);
        const target = forwarded(Value.of(decl));
        const reads = uses.filter((read) => read.name === name);
        return target !== undefined && isSource(target.name) && assigned(name).length === 1 && reads.length > 0 && !parameters.has(name) ? [{ name, decl, target, reads }] : [];
    });
};

// --- [NO_UNKNOWN_REFERENCES]

const isMismatch = (lexer: Lexer, syntax: string, value: readonly ComponentValue[]): boolean => Value.significant(value).length > 0 && Value.mismatches(lexer, syntax, value) && lexer.matchProperty('all', Value.text(value)).error !== null;

const reachable = (next: (name: string) => readonly string[], names: readonly string[], reached: ReadonlySet<string> = new Set()): ReadonlySet<string> => {
    const fresh = new Set(names.flatMap(next)).difference(reached);
    return fresh.size === 0 ? reached : reachable(next, [...fresh], reached.union(fresh));
};

const required = ({ node, body, parameters }: Definition): string | undefined => {
    const [result, ...others] = body.filter((decl) => Nodes.property(decl) === 'result');
    const name = result?.parent === node && others.length === 0 ? forwarded(Value.of(result))?.name : undefined;
    return name !== undefined && parameters.has(name) && !body.some((decl) => Nodes.property(decl) === name) ? name : undefined;
};

const calls = ({ name, signature, body, parameters, locals }: Definition) => {
    const defaults = signature.parameters.flatMap(({ defaultValue }) => Value.within(parseListOfComponentValues(defaultValue))).filter(isFunctionNode);
    return [...defaults.map((call) => ({ caller: name, callee: call.getName(), scope: parameters })), ...body.flatMap((decl) => Value.of(decl).calls).map((call) => ({ caller: name, callee: call.getName(), scope: locals }))];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const customProperties = [
    defineRule('no-raw-token-literals', {
        messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
        options: {
            tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
            types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['color', 'easing-function']))),
            allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
            ignoreColorSyntaxes: Schema.Literals(Struct.keys(NATIVE)).pipe(Schema.Array, Schema.optionalKey),
        },
        check: ({ result, sheet, lexer, options: { tokenLayers, types: configured, allowRelativeColors, ignoreColorSyntaxes }, found }) => {
            const settings = result.stylelint.config?.rules ?? {};
            const types = Option.match(decodeTypes(settings['value-type-custom-property-required-list']), { onNone: () => configured, onSome: ([names]) => names });
            const grammar = types.includes('color') ? lexer.getType('color-function')?.syntax : undefined;
            const colorFunctions = new Set(grammar?.type === 'Group' ? grammar.terms.flatMap((term) => (term.type === 'Type' ? [term.name.slice(0, -2)] : [])) : []);
            const ignored = ignoreColorSyntaxes ?? Struct.keys(NATIVE).filter((kind) => Equal.equals(settings[NATIVE[kind].rule], [NATIVE[kind].enabled]));
            const reported = Struct.keys(NATIVE).filter((kind) => !ignored.includes(kind));

            const literals = (nodes: readonly ComponentValue[], text: string): readonly ComponentValue[] =>
                nodes.flatMap((node) => {
                    const { start, end } = Value.span(node);
                    const isMissedByHost = ignoreColorSyntaxes === undefined && (Value.text([node]).includes('\\') || /[\[\]\{\}]/v.test(`${text[start - 1] ?? ''}${text[end] ?? ''}`));
                    const isRawToken = types.includes('color') && isTokenNode(node) && isFlagged(Value.color(node), isMissedByHost ? Struct.keys(NATIVE) : reported);
                    const isTyped = types.some((type) => type !== 'color' && (type !== 'easing-function' || Value.ident(node) === undefined) && Value.matches(lexer, type, [node]));
                    const isSubstitution = Value.isCall('attr', 'env', 'if', 'url', 'var')(node);
                    const isRelative = isFunctionNode(node) && Value.isIdent('from')(Value.significant(node.value)[0]);
                    const isRawColor = colorFunctions.has(Value.callee(node) ?? '') && (isRelative ? !allowRelativeColors : Value.matches(lexer, 'color-function', [node]));
                    const inner = (isFunctionNode(node) && !isSubstitution) || isSimpleBlockNode(node) ? node.value : [];
                    return isRawToken || (isTyped && !isSubstitution && !isSimpleBlockNode(node)) || isRawColor ? [node] : literals([...Value.alternatives(node).flat(), ...inner], text);
                });
            return sheet.declarations.filter((decl) => Nodes.isCustom(decl) && !Stylesheet.isWithinLayer(decl, tokenLayers)).flatMap((decl) => literals(Value.of(decl).nodes, Value.of(decl).text).map((node) => found('rejected', Value.of(decl).on(node), Value.text([node]), decl.prop)));
        },
    }),

    defineRule('no-redundant-references', {
        fixable: true,
        messages: { repeatedFallback: (name: string) => `Fallback repeats the lookup of "${name}", keep one var()`, localForward: (name: string, target: string) => `Local custom property "${name}" forwards "${target}", read the source directly` },
        options: {},
        check: ({ sheet, lexer, found }) => [
            ...sheet.calls('var').flatMap(({ value, call }) =>
                Option.toArray(repeated(value, call, lexer)).map(({ message, bindings, edits }) => {
                    const [fallback = call] = Value.significant(Value.variable(call).fallback ?? []);
                    return found(message, value.on(fallback, edits), Value.canonical(bindings.get('custom-property-name')?.nodes ?? []));
                }),
            ),
            ...sheet.functions
                .filter(({ node }) => Nodes.isFlat(node))
                .flatMap((definition) => forwards(definition).map((forward) => ({ ...forward, node: definition.node })))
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
                    return found('localForward', { ...value.on([...value.parts]), fix }, name, target.name);
                }),
        ],
    }),

    defineRule('no-shadow-root-at-property', {
        messages: { rejected: (property: string) => `Browsers ignore @property "${property}" in a shadow root's stylesheet. Register it in a stylesheet of the document` },
        options: { allowSharedSheets: Patterns },
        check: ({ sheet, options, found }) => {
            const file = sheet.root.source?.input.file;
            const isShared = (file !== undefined && options.allowSharedSheets(file)) || sheet.rules.some((rule) => Selector.of(rule).has(':root'));
            return (sheet.isShadow && !isShared ? sheet.at('property') : []).map((atRule) => found('rejected', atRule, Value.of(atRule).nodes.flatMap((part) => Value.dashed(part)?.name ?? [])[0] ?? atRule.params.trim()));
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
        check: ({ lexer, sheet, sheets, options, found }) => {
            const definitions = sheets.flatMap(({ functions }) => functions);
            const overloads = Map.groupBy(definitions, ({ name }) => name);

            // --- [SCOPES]

            const callers = Map.groupBy(definitions.flatMap(calls), ({ callee }) => callee);
            const visible = Function.memoize((definition: Definition): ReadonlySet<string> => {
                const reached = reachable((name) => (callers.get(name) ?? []).map(({ caller }) => caller), [definition.name]);
                return new Set([definition.name, ...reached].flatMap((name) => callers.get(name) ?? []).flatMap(({ scope }) => [...scope]));
            });
            const isLocal = (name: string, node: Value['node']): boolean =>
                sheet.functions.some((definition) => (definition.node === node && definition.parameters.has(name)) || (Nodes.guards(node).includes(definition.node) && definition.locals.has(name)) || ((definition.node === node || Nodes.guards(node).includes(definition.node)) && visible(definition).has(name)));

            // --- [REFUSALS]

            const checkMedia = (value: Value, features: readonly MediaFeature[]) =>
                features
                    .map((feature) => ({ name: feature.getName(), token: feature.getNameToken() }))
                    .filter(({ name }) => name.startsWith('--') && !options.ignoreCustomMedia(name) && !sheets.some((entry) => media(entry).some((defined) => defined.name === name)))
                    .map(({ name, token }) => found('customMedia', value.at({ start: token[2], end: token[3] + 1 }), name));
            const checkProperties = (value: Value, reads: ReturnType<typeof Value.reads>) =>
                reads.filter(({ name, isGuarded }) => !isGuarded && !sheets.some((entry) => known(entry).has(name)) && !options.ignoreCustomProperties(name) && !isLocal(name, value.node)).map(({ name, span }) => found('customProperty', value.at(span), name));
            const checkCall = (value: Value, call: FunctionNode) => {
                const name = call.getName();
                const refusal = Result.gen(function* () {
                    const declared = yield* Result.fromNullishOr(overloads.get(name), () => found('function', value.on(call), name));
                    const args = yield* Result.liftPredicate(
                        parseDashedFunctionArguments(call.value),
                        (parsed) => parsed !== false,
                        () => found('functionArguments', value.on(call), name),
                    );
                    const ranges = declared.map((definition) => ({ definition, minimum: definition.signature.parameters.findLastIndex(({ colon }) => colon === null) + 1, maximum: definition.signature.parameters.length }));
                    const expected = Array.dedupe(ranges.map(({ minimum, maximum }) => (minimum === maximum ? `${minimum}` : `${minimum}..${maximum}`))).join(' or ');
                    const fitting = yield* Result.liftPredicate(
                        ranges.filter((range) => Number.between(args.length, range)),
                        Array.isReadonlyArrayNonEmpty,
                        () => found('functionArity', value.on(call), name, args.length, expected),
                    );
                    const refused = fitting.flatMap(({ definition }) => Array.zip(args, definition.signature.parameters).filter(([argument, parameter]) => parameter.colon === null && parameter.getName() === required(definition) && isMismatch(lexer, parameter.getParameterType(), argument)));
                    const [first, ...others] = groups(refused, ([, parameter]) => `${parameter.getName()} ${parameter.getParameterType()}`).map(([pair]) => pair);
                    return yield* first === undefined || refused.length < fitting.length ? Result.void : Result.fail(others.length > 0 ? found('functionSignature', value.on(call), name) : found('functionArgumentType', value.on(first[0]), name, first[1].getName(), first[1].getParameterType()));
                });
                return options.ignoreFunctions(name) ? [] : Option.toArray(Result.getFailure(refusal));
            };
            const checkCalls = (value: Value, nodes: readonly ComponentValue[]) =>
                Value.within(nodes, Value.isCall('url'))
                    .filter(Value.isCustomCall)
                    .flatMap((call) => checkCall(value, call));

            // --- [DEFINITIONS]

            const checkDefault = ({ node, name }: Definition, parameter: FunctionParameter) => {
                const value = Value.of(node);
                const parsed = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue));
                const [nodes = []] = parsed === false ? [] : parsed;
                const queried = Value.within(nodes).filter(Value.isCall('media')).flatMap(Value.media);
                const syntax = parameter.getParameterType();
                return [...checkProperties(value, Value.reads(nodes)), ...checkCalls(value, nodes), ...checkMedia(value, queried), ...(isMismatch(lexer, syntax, nodes) ? [found('functionDefaultType', value.on(parameter), name, parameter.getName(), syntax)] : [])];
            };
            const checkReturns = ({ name, signature, body }: Definition) => body.filter((decl) => Nodes.property(decl) === 'result' && isMismatch(lexer, signature.getReturnType(), Value.of(decl).nodes)).map((decl) => found('functionReturnType', Value.of(decl).at(), name, signature.getReturnType()));

            const effective = new Map(
                groups(sheet.at('custom-media').length === 0 ? [] : sheets.flatMap(media), ({ name }) => name).flatMap((alternatives) => {
                    const last = Array.lastNonEmpty(alternatives);
                    return last.node.parent?.type === 'root' && alternatives.every(({ node }) => node.parent === last.node.parent) && !options.ignoreCustomMedia(last.name) ? [[last.name, last] as const] : [];
                }),
            );
            const aliases = (name: string): readonly string[] => Value.features(effective.get(name)?.definition.mediaQueryList ?? []).flatMap((feature) => (isMediaFeatureBoolean(feature.feature) ? [feature.getName()] : []));
            const cycles = [...effective.values()].filter(({ node, name }) => node.parent === sheet.root && reachable(aliases, [name]).has(name));

            const written = sheet.declarations.filter(({ value }) => value.includes('--') || value.includes('\\')).map(Value.of);
            const containers = sheet.at('container').map(Value.of);
            return [
                ...written.flatMap((value) => [...checkProperties(value, Value.reads(value.nodes)), ...checkCalls(value, value.nodes)]),
                ...containers.flatMap((value) => [...checkProperties(value, Value.queries(value.nodes)), ...checkCalls(value, value.nodes)]),
                ...sheet.mediaFeatures.flatMap(({ value, feature }) => checkMedia(value, [feature])),
                ...sheet.functions.flatMap((definition) => [...definition.signature.parameters.flatMap((parameter) => checkDefault(definition, parameter)), ...checkReturns(definition)]),
                ...cycles.flatMap(({ name, node, definition }) => Array.fromNullishOr(definition.getNameToken()).map((token) => found('customMediaCycle', Value.of(node).at({ start: token[2], end: token[3] + 1 }), name))),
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
        check: ({ sheet, sheets, lexer, options, found }) => {
            const isReserved = (type: string): boolean =>
                Value.parse(type).some((term) => {
                    const ident = Value.token(term, isTokenIdent)?.[4].value ?? '';
                    return /^[\-a-z]+$/iv.test(ident) && (lexer.matchType('custom-ident', ident).error?.name === 'SyntaxMatchError' || lexer.matchProperty('all', ident).error === null);
                });
            const checkRegistration = ({ node, names: [name], type, syntax, initial }: ReturnType<typeof registrations>[number]) => {
                const reserved = isReserved(type);
                const isMalformed = syntax !== undefined && lexer.matchType('type()', `type(${type})`).error !== null;
                const { value, nodes } = reserved || isMalformed || initial === undefined ? { value: Value.of(node), nodes: [] } : initial;
                const dependent = Value.within(nodes, (part) => !isFunctionNode(part) || Value.isCall('var')(part)).filter((part) => {
                    const isRelative = type !== '*' && /^(?:r?(?:cap|ch|em|ex|ic|lh)|cq(?:[bhiw]|max|min))$/iv.test(Value.token(part, isTokenDimension)?.[4].unit ?? '');
                    return isRelative || (Value.isCall('var')(part) && value.node === node);
                });
                const isMismatched = initial !== undefined && !reserved && !isMalformed && dependent.length === 0 && Value.mismatches(lexer, type, nodes);
                const site = nodes.length === 0 ? value.at({ start: value.text.length, end: value.text.length }) : value.on([...nodes]);
                return name === undefined
                    ? []
                    : [...(reserved && syntax !== undefined ? [found('invalidSyntax', syntax.at(), name, type)] : []), ...(isMismatched ? [found('mismatchedInitialValue', site, name, type)] : []), ...dependent.map((part) => found('dependentInitialValue', value.on(part), Value.text([part]), name))];
            };
            const untyped = sheet.transitions
                .flatMap(({ value, tokens, isDiscrete }) => (isDiscrete ? [] : tokens.flatMap((token) => Value.dashed(token) ?? [])).map((read) => ({ ...read, value })))
                .filter(({ name }) => !options.registeredProperties(name) && !sheets.some((entry) => registrations(entry).some(({ names, type }) => type !== '*' && type !== '' && names.includes(name))));
            return [...registrations(sheet).flatMap(checkRegistration), ...untyped.map(({ name, span, value }) => found('untyped', value.at(span), name, value.node.type === 'decl' ? value.node.prop : value.node.name))];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { customProperties };
