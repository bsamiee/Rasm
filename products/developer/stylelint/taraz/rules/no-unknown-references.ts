import { type ComponentValue, type FunctionNode, isFunctionNode, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { type CustomMedia, isMediaFeatureBoolean, type MediaFeature } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Array, Function, Graph, Match, Number, Option } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mayReference = (text: string): boolean => text.includes('--') || text.includes('\\');

const isMismatch = (lexer: Lexer, syntax: string, value: readonly ComponentValue[]): boolean => Value.significant(value).length > 0 && Value.mismatches(lexer, syntax, value) && lexer.matchProperty('all', stringify([[...value]])).error !== null;

const define = (sheet: Sheet) => {
    const bodies = Map.groupBy(sheet.at('function').length === 0 ? [] : sheet.properties.flatMap(([, declarations]) => declarations), (decl) => Option.getOrUndefined(Sheet.enclosingFunction(decl)));
    return sheet.at('function').flatMap((node) =>
        Array.fromOption(Sheet.signature(Value.of(node))).map((signature) => {
            const body = bodies.get(node) ?? [];
            const parameters = new Set(signature.parameters.map((parameter) => parameter.getName()));
            const locals = new Set(body.filter(Sheet.isCustom).map(Sheet.property));
            const returned = body.filter((decl) => Sheet.property(decl) === 'result');
            const [value, ...rest] = returned.length === 1 ? returned.flatMap((decl) => (decl.parent === node ? Value.significant(Value.of(decl).nodes) : [])) : [];
            const lookup = isFunctionNode(value) && rest.length === 0 && Value.isCall('var')(value) ? Value.variable(value) : undefined;
            const required = lookup?.fallback === undefined ? Option.getOrUndefined(lookup?.target ?? Option.none())?.name : undefined;
            return { node, name: signature.getName(), signature, body, parameters, locals: parameters.union(locals), required: required === undefined || locals.has(required) ? undefined : required };
        }),
    );
};

const callGraph = (functions: ReadonlyMap<string, ReturnType<typeof define>>) => {
    const entries = new Map(functions.keys().map((name, index) => [name, index] as const));
    const calls = (nodes: readonly ComponentValue[]) => Value.calls(nodes).flatMap((call) => Array.fromNullishOr(entries.get(call.getName())));
    const graph = Graph.directed<string, ReadonlySet<string>>((mutable) => {
        entries.forEach((_, name) => Graph.addNode(mutable, name));
        [...functions.values()].flat().forEach(({ name, signature, body, parameters, locals }) => {
            const edges = [
                ...signature.parameters.flatMap((parameter) => calls(parseListOfComponentValues(parameter.defaultValue)).map((callee) => [callee, parameters] as const)),
                ...body.filter(({ value }) => mayReference(value)).flatMap((decl) => calls(Value.of(decl).nodes).map((callee) => [callee, locals] as const)),
            ];
            edges.forEach(([callee, scope]) => Graph.addEdge(mutable, entries.get(name) ?? callee, callee, scope));
        });
    });
    return Function.memoize(({ name }: ReturnType<typeof define>[number]) => {
        const reached = graph.pipe(Graph.dfs({ start: Array.fromNullishOr(entries.get(name)), direction: 'incoming' }), Graph.indices, Iterator.from);
        return new Set(reached.flatMap((callee) => Graph.incomingEdges(graph, callee)).flatMap((edge) => Array.fromOption(Graph.getEdge(graph, edge)).flatMap(({ data }) => [...data])));
    });
};

const cycles = (queries: ReadonlyMap<string, CustomMedia>): ReadonlySet<string> => {
    const entries = new Map(queries.keys().map((name, index) => [name, index] as const));
    const graph = Graph.directed<string, undefined>((mutable) => {
        entries.forEach((_, name) => Graph.addNode(mutable, name));
        queries.forEach((definition, name) => {
            Value.media(definition)
                .filter(({ feature }) => isMediaFeatureBoolean(feature))
                .flatMap((feature) => Array.fromNullishOr(entries.get(feature.getName())))
                .forEach((target) => Graph.addEdge(mutable, entries.get(name) ?? target, target, undefined));
        });
    });
    return new Set(
        Graph.stronglyConnectedComponents(graph)
            .filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first)))
            .flat()
            .flatMap((index) => Array.fromOption(Graph.getNode(graph, index))),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownReferences = LintRule.make(import.meta.url, {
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
    options: { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns },
    check: ({ root, lexer, sheet, references, registry, options, found }) => {
        const sheets = [sheet, ...references];
        const definitions = sheets.flatMap(define);
        const byNode = new Map(definitions.map((definition) => [definition.node, definition]));
        const functions = Map.groupBy(definitions, ({ name }) => name);
        const inherited = callGraph(functions);

        const media = (value: Value, feature: MediaFeature) => {
            const name = feature.getName();
            const [, , start, end] = feature.getNameToken();
            return name.startsWith('--') && !registry.customMedia.has(name) && !options.ignoreCustomMedia(name) ? [found('customMedia', value.at({ start, end: end + 1 }), name)] : [];
        };
        const invocation = (value: Value, fn: FunctionNode): readonly ReturnType<typeof found>[] => {
            const name = fn.getName();
            const site = value.at(Value.span(fn));
            const args = parseDashedFunctionArguments(fn.value) || undefined;
            const ranges = (functions.get(name) ?? []).map(({ signature: { parameters }, required }) => ({ parameters, required, minimum: parameters.findLastIndex(({ colon }) => colon === null) + 1, maximum: parameters.length }));
            const candidates = ranges.filter((range) => args !== undefined && Number.between(args.length, range));
            const rejected = candidates.map(({ parameters, required }) =>
                Array.zip(args ?? [], parameters)
                    .filter(([argument, parameter]) => required === parameter.getName() && parameter.colon === null && isMismatch(lexer, parameter.getParameterType(), argument))
                    .map(([argument, parameter]) => ({ parameter: parameter.getName(), syntax: parameter.getParameterType(), span: Value.span(argument) })),
            );
            const distinct = Array.dedupeWith(rejected.flat(), (left, right) => left.parameter === right.parameter && left.syntax === right.syntax);
            return Match.value({ known: ranges.length > 0, parsed: args !== undefined, accepted: candidates.length > 0, typed: rejected.some(Array.isArrayEmpty) }).pipe(
                Match.when({ known: false }, () => [found('function', site, name)]),
                Match.when({ parsed: false }, () => [found('functionArguments', site, name)]),
                Match.when({ accepted: false }, () => [found('functionArity', site, name, args?.length ?? 0, Array.dedupe(ranges.map(({ minimum, maximum }) => (minimum === maximum ? String(minimum) : `${minimum}..${maximum}`))).join(' or '))]),
                Match.when({ typed: true }, () => []),
                Match.orElse(() => (distinct.length > 1 ? [found('functionSignature', site, name)] : distinct.map(({ parameter, syntax, span }) => found('functionArgumentType', value.at(span), name, parameter, syntax)))),
            );
        };
        const read = (value: Value, kind: 'var' | 'style', nodes = value.nodes): readonly ReturnType<typeof found>[] => {
            const owner = Sheet.isAt('function')(value.node) ? value.node : Option.getOrUndefined(Sheet.enclosingFunction(value.node));
            const definition = owner && byNode.get(owner);
            const scope = owner === value.node ? definition?.parameters : definition?.locals;
            return Value.reads(nodes, {
                kind,
                property: ({ name, span }) => (registry.customProperties.has(name) || options.ignoreCustomProperties(name) || scope?.has(name) === true || (definition !== undefined && inherited(definition).has(name)) ? [] : [found('customProperty', value.at(span), name)]),
                call: (fn) => {
                    const name = fn.getName();
                    const features = value.node === owner && Value.isCall('media')(fn) ? Value.media(fn) : [];
                    return name.startsWith('--') && !options.ignoreFunctions(name) ? invocation(value, fn) : features.flatMap((feature) => media(value, feature));
                },
            });
        };

        const customMedia = Map.groupBy(
            (sheet.at('custom-media').length === 0 ? [] : sheets).flatMap((source) => source.at('custom-media').flatMap((node) => Array.fromOption(Sheet.customMedia(Value.of(node))).map((definition) => ({ node, definition })))),
            ({ definition }) => definition.getName(),
        );
        const queries = [...customMedia].flatMap(([name, alternatives]) => {
            const last = alternatives.at(-1);
            return last?.node.parent?.type === 'root' && !options.ignoreCustomMedia(name) && alternatives.every(({ node }) => node.parent === last.node.parent) ? [{ name, ...last }] : [];
        });
        const cyclic = cycles(new Map(queries.map(({ name, definition }) => [name, definition])));
        return [
            ...sheet.properties.flatMap(([, declarations]) => declarations.filter(({ value }) => mayReference(value)).flatMap((decl) => read(Value.of(decl), 'var'))),
            ...sheet.declared('result').flatMap((decl) => {
                const signature = Option.getOrUndefined(Option.map(Sheet.enclosingFunction(decl), (owner) => byNode.get(owner)?.signature));
                const value = Value.of(decl);
                return signature !== undefined && isMismatch(lexer, signature.getReturnType(), value.nodes) ? [found('functionReturnType', value.at({ start: 0, end: value.source.length }), signature.getName(), signature.getReturnType())] : [];
            }),
            ...sheet
                .at('container')
                .filter(({ params }) => mayReference(params))
                .flatMap((node) => read(Value.of(node), 'style')),
            ...sheet.mediaFeatures.flatMap(({ value, feature }) => media(value, feature)),
            ...queries.filter(({ name, node }) => node.parent === root && cyclic.has(name)).flatMap(({ name, node, definition }) => Array.fromNullishOr(definition.getNameToken()).map(([, , start, end]) => found('customMediaCycle', Value.of(node).at({ start, end: end + 1 }), name))),
            ...definitions
                .filter(({ node }) => node.root() === root)
                .flatMap(({ node, name, signature }) =>
                    signature.parameters.flatMap((parameter) => {
                        const [nodes = []] = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue)) || [];
                        const syntax = parameter.getParameterType();
                        const value = Value.of(node);
                        return [...read(value, 'var', nodes), ...(isMismatch(lexer, syntax, nodes) ? [found('functionDefaultType', value.at(Value.span(parameter)), name, parameter.getName(), syntax)] : [])];
                    }),
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
