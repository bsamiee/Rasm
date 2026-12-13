import { type ComponentValue, isFunctionNode, isSimpleBlockNode, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import type { MediaFeature } from '@csstools/media-query-list-parser';
import { Array, Function, Graph, Match, Number, Option, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const messages = {
    customProperty: (prop: string) => `Unexpected unknown custom property "${prop}"`,
    customMedia: (name: string) => `Unexpected unknown custom media query "${name}"`,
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

const noUnknownReferences = LintRule.make({
    name: 'no-unknown-references',
    messages,
    options: { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns },
    compile: (options) => options,
    check: ({ root, result, sheet, resolved, options }) => {
        const lexer = Value.lexer(result);
        const definitions = new Map(
            new Set([...result.stylelint.referenceRoots, root]).values().flatMap((source) => {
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
                            const values = returned.length === 1 && output?.parent === node ? Value.significant(Value.of(output)) : [];
                            const [value] = values.length === 1 ? values : [];
                            const [argument, fallback] = value !== undefined && Value.isCall('var')(value) ? Value.args(value) : [];
                            const forwarded = fallback === undefined && argument !== undefined ? Value.significant(argument) : [];
                            const [single] = forwarded.length === 1 ? forwarded : [];
                            const required = single === undefined ? undefined : Option.getOrUndefined(Value.dashed(single))?.name;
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
                            [locals, body.filter(({ value }) => mayReference(value)).flatMap((decl) => calls(Value.of(decl)))],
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
                graph.pipe(Graph.dfs({ start, direction: 'incoming' }), Graph.indices, Iterator.from)
                    .flatMap((callee) => Graph.incomingEdges(graph, callee))
                    .flatMap((edge) => graph.pipe(Graph.getEdge(edge), Option.map(({ data }) => data), Option.getOrElse(Array.empty))),
            );
        });
        const mismatch = (syntax: string, value: readonly ComponentValue[]): boolean =>
            syntax !== '*' &&
            Value.significant(value).length > 0 &&
            value.every((node) => !isSimpleBlockNode(node) && (!isFunctionNode(node) || Option.isSome(Value.color(node)))) &&
            Option.exists(lexer, (grammar) =>
                Result.try(() => {
                    const text = stringify([[...value]]);
                    const { error } = grammar.match(syntax, text);
                    return error?.name === 'SyntaxMatchError' && 'rawMessage' in error && error.rawMessage === 'Mismatch' && grammar.matchProperty('all', text).error !== null;
                }).pipe(Result.getOrElse(() => false)),
            );

        const media = (node: AtRule | Declaration, feature: MediaFeature): readonly Finding[] => {
            const name = feature.getName();
            const token = feature.getNameToken();
            return name.startsWith('--') && !resolved.customMedia.has(name) && !options.ignoreCustomMedia(name) ? [{ node, message: 'customMedia', args: [name], span: Value.at(node, { start: token[2], end: token[3] + 1 }) }] : [];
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
                                    const rejected = candidates.map(({ parameters, required }) =>
                                        Array.zip(args, parameters).flatMap(([argument, parameter]) => {
                                            const syntax = parameter.getParameterType();
                                            return required === parameter.getName() && parameter.colon === null && mismatch(syntax, argument) ? [{ node, message: 'functionArgumentType' as const, args: [name, required, syntax] as const, span: value.at(Value.span(argument)) }] : [];
                                        }),
                                    );
                                    const first = rejected[0] ?? [];
                                    return Match.value(rejected).pipe(
                                        Match.when((items) => items.some(Array.isReadonlyArrayEmpty), Array.empty),
                                        Match.when((items) => items.every((findings) => findings[0]?.args[1] === first[0]?.args[1] && findings[0]?.args[2] === first[0]?.args[2]), () => first),
                                        Match.orElse(() => [{ node, message: 'functionSignature' as const, args: [name] as const, span }]),
                                    );
                                }).pipe(Result.merge),
                        ),
                        Match.orElse(() => (Sheet.at('function')(node) && Value.isCall('media')(fn) ? Value.media(fn).flatMap((feature) => media(node, feature)) : [])),
                    );
                },
            });

        return [
            ...sheet.declarations
                .filter((node) => mayReference(node.value) || node.prop.toLowerCase() === 'result')
                .flatMap((node) => {
                    const owner = Option.getOrUndefined(Sheet.enclosingFunction(node));
                    const signature = node.prop.toLowerCase() === 'result' && owner !== undefined ? definitions.get(owner)?.signature : undefined;
                    const value = signature !== undefined || mayReference(node.value) ? Value.parsed(node) : undefined;
                    const reads = value !== undefined && mayReference(node.value) ? references(value, 'var', owner) : [];
                    const syntax = signature?.getReturnType();
                    return value !== undefined && signature !== undefined && syntax !== undefined && mismatch(syntax, value.nodes) ? [...reads, { node, message: 'functionReturnType' as const, args: [signature.getName(), syntax] as const, span: value.at({ start: 0, end: value.source.length }) }] : reads;
                }),
            ...sheet.atRules
                .filter(Sheet.at('container'))
                .filter(({ params }) => mayReference(params))
                .flatMap((node) => references(Value.parsed(node), 'style', Option.getOrUndefined(Sheet.enclosingFunction(node)))),
            ...sheet.mediaFeatures().flatMap(({ node, feature }) => media(node, feature)),
            ...sheet.atRules.filter(Sheet.at('function')).flatMap((node) =>
                Option.toArray(Sheet.signature(node)).flatMap((definition) => {
                    return definition.parameters.flatMap((parameter) => {
                        const parsed = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue));
                        const nodes = parsed === false ? [] : (parsed[0] ?? []);
                        const syntax = parameter.getParameterType();
                        return [...references(Value.parsed(node), 'var', node, nodes), ...(mismatch(syntax, nodes) ? [{ node, message: 'functionDefaultType' as const, args: [definition.getName(), parameter.getName(), syntax] as const, span: Value.at(node, Value.span(parameter)) }] : [])];
                    });
                }),
            ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
