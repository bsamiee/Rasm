import { type ComponentValue, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { isMediaFeatureBoolean, type MediaFeature } from '@csstools/media-query-list-parser';
import { Array, Function, Graph, Match, Number, Option, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const messages = {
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
};

// --- [TYPES] ---------------------------------------------------------------------------

type Finding = {
    [Message in keyof typeof messages]: { readonly node: AtRule | Declaration; readonly message: Message; readonly args: Readonly<Parameters<(typeof messages)[Message]>>; readonly span: ReturnType<typeof Value.span> };
}[keyof typeof messages];

// --- [OPERATIONS] ----------------------------------------------------------------------

const mayReference = (text: string): boolean => text.includes('--') || text.includes('\\');

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownReferences = LintRule.make(import.meta.url, {
    messages,
    options: { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns },
    check: ({ root, result, sheet, resolved, options }) => {
        const lexer = Value.lexer(result);
        const roots = [...new Set([root, ...result.stylelint.referenceRoots.filter((source) => root.source?.input.file === undefined || source.source?.input.file !== root.source.input.file)])];
        const definitions = new Map(
            roots.values().flatMap((source) => {
                const { declarations, atRules } = Sheet.index(source);
                const bodies = Function.memoize((nodes: typeof declarations) => Map.groupBy(nodes, (decl) => Option.getOrUndefined(Sheet.enclosingFunction(decl))));
                return atRules
                    .values()
                    .filter(Sheet.at('function'))
                    .flatMap((node) =>
                        Option.toArray(Sheet.signature(node)).map((signature) => {
                            const body = bodies(declarations).get(node) ?? [];
                            const parameters = new Set(signature.parameters.map((parameter) => parameter.getName()));
                            const locals = new Set(body.flatMap((decl) => Option.toArray(Sheet.customProperty(decl))));
                            const returned = body.filter((decl) => decl.prop.toLowerCase() === 'result');
                            const [output] = returned;
                            const values = returned.length === 1 && output?.parent === node ? Value.significant(Value.of(output).nodes) : [];
                            const [value] = values.length === 1 ? values : [];
                            const lookup = value !== undefined && Value.isCall('var')(value) ? Value.variable(value) : undefined;
                            const required = lookup?.fallback === undefined ? Option.getOrUndefined(lookup?.target ?? Option.none())?.name : undefined;
                            return [node, { signature, body, parameters, locals: parameters.union(locals), required: required === undefined || locals.has(required) ? undefined : required }] as const;
                        }),
                    );
            }),
        );
        const functions = Map.groupBy(definitions.values(), ({ signature }) => signature.getName());
        const callers = Function.memoize((byName: typeof functions) => {
            const graph = Graph.beginMutation(Graph.directed<string, ReadonlySet<string>>());
            const entries = new Map(byName.keys().map((name) => [name, Graph.addNode(graph, name)] as const));
            const calls = (nodes: readonly ComponentValue[]) => Value.reads(nodes, { kind: 'var', property: Array.empty, call: (call) => Array.fromNullishOr(entries.get(call.getName())) });
            entries.forEach((caller, name) =>
                byName.get(name)?.forEach(({ signature, body, parameters, locals }) =>
                    (
                        [
                            [parameters, signature.parameters.flatMap((parameter) => calls(parseListOfComponentValues(parameter.defaultValue)))],
                            [locals, body.filter(({ value }) => mayReference(value)).flatMap((decl) => calls(Value.of(decl).nodes))],
                        ] as const
                    ).forEach(([scope, targets]) =>
                        new Set(targets).forEach((callee) => {
                            Graph.addEdge(graph, caller, callee, scope);
                        }),
                    ),
                ),
            );
            return { entries, graph: Graph.endMutation(graph) };
        });
        const inherited = Function.memoize((owner: AtRule) => {
            const { entries, graph } = callers(functions);
            const name = definitions.get(owner)?.signature.getName();
            const start = Array.fromNullishOr(name === undefined ? undefined : entries.get(name));
            return new Set(
                graph
                    .pipe(Graph.dfs({ start, direction: 'incoming' }), Graph.indices, Iterator.from)
                    .flatMap((callee) => Graph.incomingEdges(graph, callee))
                    .flatMap((edge) =>
                        graph.pipe(
                            Graph.getEdge(edge),
                            Option.map(({ data }) => data),
                            Option.getOrElse(Array.empty),
                        ),
                    ),
            );
        });
        const mismatch = (syntax: string, value: readonly ComponentValue[]): boolean => Value.significant(value).length > 0 && Option.exists(lexer, (grammar) => Value.mismatches(grammar, syntax, value) && grammar.matchProperty('all', stringify([[...value]])).error !== null);

        const media = (node: AtRule | Declaration, feature: MediaFeature): readonly Finding[] => {
            const name = feature.getName();
            const token = feature.getNameToken();
            return name.startsWith('--') && !resolved.customMedia.has(name) && !options.ignoreCustomMedia(name) ? [{ node, message: 'customMedia', args: [name], span: Value.of(node).at({ start: token[2], end: token[3] + 1 }) }] : [];
        };
        const references = (value: Value, kind: 'var' | 'style', owner?: AtRule, nodes = value.nodes): readonly Finding[] =>
            Value.reads<Finding>(nodes, {
                kind,
                property: ({ name, span }) =>
                    resolved.customProperties.has(name) || options.ignoreCustomProperties(name) || (owner !== undefined && ((owner === value.node ? definitions.get(owner)?.parameters : definitions.get(owner)?.locals)?.has(name) === true || inherited(owner).has(name)))
                        ? []
                        : [{ node: value.node, message: 'customProperty', args: [name], span: value.at(span) }],
                call: (fn) => {
                    const name = fn.getName();
                    const { node } = value;
                    return Match.value(name).pipe(
                        Match.withReturnType<readonly Finding[]>(),
                        Match.when(
                            (candidate) => candidate.startsWith('--') && !options.ignoreFunctions(candidate),
                            () =>
                                Result.gen(function* () {
                                    const span = value.at(Value.span(fn));
                                    const alternatives = yield* Result.fromNullishOr(functions.get(name), (): readonly Finding[] => [{ node, message: 'function', args: [name], span }]);
                                    const args = yield* Result.liftPredicate(
                                        parseDashedFunctionArguments(fn.value),
                                        (parsed) => parsed !== false,
                                        (): readonly Finding[] => [{ node, message: 'functionArguments', args: [name], span }],
                                    );
                                    const ranges = alternatives.map(({ signature: { parameters }, required }) => ({ parameters, required, minimum: parameters.findLastIndex(({ colon }) => colon === null) + 1, maximum: parameters.length }));
                                    const candidates = yield* Result.liftPredicate(
                                        ranges.filter((range) => Number.between(args.length, range)),
                                        Array.isArrayNonEmpty,
                                        (): readonly Finding[] => [
                                            {
                                                node,
                                                message: 'functionArity',
                                                args: [name, args.length, Array.dedupe(ranges.map(({ minimum, maximum }) => (minimum === maximum ? String(minimum) : `${minimum}..${maximum}`))).join(' or ')],
                                                span,
                                            },
                                        ],
                                    );
                                    const rejected = yield* Result.liftPredicate(
                                        candidates.map(({ parameters, required }) =>
                                            Array.zip(args, parameters).flatMap(([argument, parameter]) => {
                                                const syntax = parameter.getParameterType();
                                                return required === parameter.getName() && parameter.colon === null && mismatch(syntax, argument) ? [{ node, message: 'functionArgumentType' as const, args: [name, required, syntax] as const, span: value.at(Value.span(argument)) }] : [];
                                            }),
                                        ),
                                        (items) => items.every((findings) => findings.length > 0),
                                        (): readonly Finding[] => [],
                                    );
                                    const first = rejected[0] ?? [];
                                    return rejected.every((findings) => findings[0]?.args[1] === first[0]?.args[1] && findings[0]?.args[2] === first[0]?.args[2]) ? first : [{ node, message: 'functionSignature' as const, args: [name] as const, span }];
                                }).pipe(Result.merge),
                        ),
                        Match.orElse(() => (Sheet.at('function')(node) && Value.isCall('media')(fn) ? Value.media(fn).flatMap((feature) => media(node, feature)) : [])),
                    );
                },
            });

        const mediaFeatures = sheet.mediaFeatures();
        const customMedia = Sheet.at('custom-media');
        const declarations = Map.groupBy(
            sheet.atRules.some(customMedia)
                ? roots.values().flatMap((source) =>
                      Sheet.index(source)
                          .atRules.filter(customMedia)
                          .flatMap((node) => Option.toArray(Sheet.customMedia(node)).map((definition) => ({ node, definition }))),
                  )
                : [],
            ({ definition }) => definition.getName(),
        );
        const queries = new Map(
            declarations.entries().flatMap(([name, alternatives]) => {
                const last = alternatives.at(-1);
                return last?.node.parent?.type === 'root' && !options.ignoreCustomMedia(name) && alternatives.every(({ node }) => node.parent === last.node.parent) ? [[name, last] as const] : [];
            }),
        );
        const graph = Graph.directed<string, undefined>((mutable) => {
            const indices = new Map(queries.keys().map((name) => [name, Graph.addNode(mutable, name)] as const));
            indices.forEach((from, name) =>
                Array.fromNullishOr(queries.get(name))
                    .flatMap(({ definition }) => Value.media(definition))
                    .filter(({ feature }) => isMediaFeatureBoolean(feature))
                    .flatMap((feature) => Array.fromNullishOr(indices.get(feature.getName())))
                    .forEach((to) => {
                        Graph.addEdge(mutable, from, to, undefined);
                    }),
            );
        });
        const cyclic = new Set(
            graph
                .pipe(Graph.stronglyConnectedComponents)
                .flatMap(([first, ...rest]) => (first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first)) ? [first, ...rest] : []))
                .flatMap((index) => graph.pipe(Graph.getNode(index), Option.toArray)),
        );
        return [
            ...sheet.declarations
                .filter((node) => mayReference(node.value) || node.prop.toLowerCase() === 'result')
                .flatMap((node) => {
                    const owner = Option.getOrUndefined(Sheet.enclosingFunction(node));
                    const signature = node.prop.toLowerCase() === 'result' && owner !== undefined ? definitions.get(owner)?.signature : undefined;
                    const value = signature !== undefined || mayReference(node.value) ? Value.of(node) : undefined;
                    const reads = value !== undefined && mayReference(node.value) ? references(value, 'var', owner) : [];
                    const syntax = signature?.getReturnType();
                    return value !== undefined && signature !== undefined && syntax !== undefined && mismatch(syntax, value.nodes) ? [...reads, { node, message: 'functionReturnType' as const, args: [signature.getName(), syntax] as const, span: value.at({ start: 0, end: value.source.length }) }] : reads;
                }),
            ...sheet.atRules
                .filter(Sheet.at('container'))
                .filter(({ params }) => mayReference(params))
                .flatMap((node) => references(Value.of(node), 'style', Option.getOrUndefined(Sheet.enclosingFunction(node)))),
            ...mediaFeatures.flatMap(({ node, feature }) => media(node, feature)),
            ...queries.entries().flatMap(([name, { node, definition }]) => (node.parent === root && cyclic.has(name) ? Array.fromNullishOr(definition.getNameToken()).map((token): Finding => ({ node, message: 'customMediaCycle', args: [name], span: Value.of(node).at({ start: token[2], end: token[3] + 1 }) })) : [])),
            ...sheet.atRules.filter(Sheet.at('function')).flatMap((node) =>
                Option.toArray(Sheet.signature(node)).flatMap((definition) =>
                    definition.parameters.flatMap((parameter) => {
                        const parsed = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue));
                        const nodes = parsed === false ? [] : (parsed[0] ?? []);
                        const syntax = parameter.getParameterType();
                        const value = Value.of(node);
                        return [...references(value, 'var', node, nodes), ...(mismatch(syntax, nodes) ? [{ node, message: 'functionDefaultType' as const, args: [definition.getName(), parameter.getName(), syntax] as const, span: value.at(Value.span(parameter)) }] : [])];
                    }),
                ),
            ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
