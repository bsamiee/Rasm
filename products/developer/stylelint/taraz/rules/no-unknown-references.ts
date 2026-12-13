import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { type CustomFunction, parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Array, Number, Option, Result } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPAQUE = new Set(['attr', 'url']);
const mayReference = (text: string): boolean => text.includes('--') || text.includes('\\');

// --- [OPERATIONS] ----------------------------------------------------------------------

const arity = ({ parameters }: CustomFunction) => ({ minimum: 1 + parameters.findLastIndex(({ colon }) => colon === null), maximum: parameters.length });

const mismatch = (lexer: ReturnType<typeof Value.lexer>, syntax: string, value: readonly ComponentValue[]): boolean =>
    syntax !== '*' &&
    Array.isReadonlyArrayNonEmpty(Value.significant(value)) &&
    value.every((node) => !isSimpleBlockNode(node) && (!isFunctionNode(node) || Option.isSome(Value.color(node)))) &&
    Option.exists(lexer, (grammar) =>
        Result.try(() => {
            const text = stringify([[...value]]);
            const { error } = grammar.match(syntax, text);
            return error?.name === 'SyntaxMatchError' && 'rawMessage' in error && error.rawMessage === 'Mismatch' && grammar.matchProperty('all', text).error !== null;
        }).pipe(Result.getOrElse(() => false)),
    );

const call = (node: AtRule | Declaration, fn: FunctionNode, definitions: readonly CustomFunction[], lexer: ReturnType<typeof Value.lexer>) => {
    const name = fn.getName();
    const span = Value.at(node, Value.span(fn));
    const args = Value.significant(fn.value).length === 0 ? [] : parseDashedFunctionArguments([...fn.value]);
    const candidates = args === false ? [] : definitions.filter((definition) => Number.between(args.length, arity(definition)));
    const types =
        args === false
            ? []
            : candidates.map(({ parameters }) =>
                  Array.zip(args, parameters).flatMap(([argument, parameter]) => {
                      const syntax = parameter.getParameterType();
                      return mismatch(lexer, syntax, argument) ? [{ node, message: 'functionArgumentType' as const, args: [name, parameter.getName(), syntax] as const, span }] : [];
                  }),
              );
    return definitions.length === 0
        ? [{ node, message: 'function' as const, args: [name] as const, span }]
        : args === false
          ? [{ node, message: 'functionArguments' as const, args: [name] as const, span }]
          : candidates.length === 0
            ? [{
                  node,
                  message: 'functionArity' as const,
                  args: [name, args.length, Array.dedupe(definitions.map((definition) => {
                      const { minimum, maximum } = arity(definition);
                      return minimum === maximum ? String(minimum) : `${minimum}..${maximum}`;
                  })).join(' or ')] as const,
                  span,
              }]
            : types.some(Array.isReadonlyArrayEmpty) ? [] : candidates.length === 1 ? types[0] ?? [] : [{ node, message: 'functionSignature' as const, args: [name] as const, span }];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownReferences = LintRule.make({
    name: 'no-unknown-references',
    messages: {
        customProperty: (prop: string) => `Unexpected unknown custom property "${prop}"`,
        customMedia: (name: string) => `Unexpected unknown custom media query "${name}"`,
        function: (name: string) => `Unexpected unknown custom function "${name}()"`,
        functionArity: (name: string, actual: number, expected: string) => `Custom function "${name}()" expects ${expected} argument(s), received ${actual}`,
        functionArguments: (name: string) => `Custom function "${name}()" has malformed arguments`,
        functionArgumentType: (name: string, parameter: string, syntax: string) => `Argument "${parameter}" in "${name}()" does not match "${syntax}"`,
        functionSignature: (name: string) => `Arguments in "${name}()" match none of its declared signatures`,
        functionDefaultType: (name: string, parameter: string, syntax: string) => `Default for "${parameter}" in "${name}()" does not match "${syntax}"`,
        functionReturnType: (name: string, syntax: string) => `Result of "${name}()" does not match "${syntax}"`,
    },
    options: { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns },
    compile: (options) => options,
    check: ({ result, sheet, resolved, options }) => {
        const lexer = Value.lexer(result);
        const scopes = new WeakMap<AtRule, ReadonlySet<string>>();
        const references = (node: AtRule | Declaration, nodes: readonly ComponentValue[], kind: 'var' | 'style', locals: ReadonlySet<string> | undefined) => [
            ...Value.reads(nodes, { kind })
                .filter(({ name }) => !resolved.hasCustomProperty(name) && !options.ignoreCustomProperties(name) && locals?.has(name) !== true)
                .map(({ name, span }) => ({ node, message: 'customProperty' as const, args: [name] as const, span: Value.at(node, span) })),
            ...Value.collect(nodes, (item) => {
                const name = isFunctionNode(item) ? item.getName() : '';
                return OPAQUE.has(name.toLowerCase()) ? { recurse: false } : {
                    emit: isFunctionNode(item) && name.startsWith('--') && !options.ignoreFunctions(name) ? call(node, item, resolved.functions.get(name) ?? [], lexer) : [],
                };
            }),
        ];
        return [
            ...[
                ...sheet.declarations.values().filter(({ value }) => mayReference(value)).map((node) => ({ node, kind: 'var' as const })),
                ...sheet.atRules.values().filter(Sheet.at('container')).filter(({ params }) => mayReference(params)).map((node) => ({ node, kind: 'style' as const })),
            ].flatMap(({ node, kind }) => references(node, Value.of(node), kind, Option.getOrUndefined(Option.map(Sheet.enclosingFunction(node), (owner) => scopes.getOrInsertComputed(owner, Sheet.functionScope))))),
            ...sheet
                .mediaFeatures()
                .filter(({ feature }) => feature.getName().startsWith('--') && !resolved.hasCustomMedia(feature.getName()) && !options.ignoreCustomMedia(feature.getName()))
                .map(({ node, feature }) => ({ node, message: 'customMedia' as const, args: [feature.getName()] as const, span: Value.at(node, Value.span(feature.feature.name.name)) })),
            ...sheet.atRules.filter(Sheet.at('function')).flatMap((node) =>
                Option.toArray(Sheet.signature(node)).flatMap((definition) => {
                    const parameters = new Set(definition.parameters.map((parameter) => parameter.getName()));
                    return definition.parameters.flatMap((parameter) => {
                        const value = parseListOfComponentValues(parameter.defaultValue);
                        const syntax = parameter.getParameterType();
                        return [
                            ...references(node, value, 'var', parameters),
                            ...(mismatch(lexer, syntax, value)
                                ? [{ node, message: 'functionDefaultType' as const, args: [definition.getName(), parameter.getName(), syntax] as const, span: Value.at(node, Value.span(parameter)) }]
                                : []),
                        ];
                    });
                }),
            ),
            ...sheet.declarations.filter((node) => node.prop.toLowerCase() === 'result').flatMap((node) =>
                Option.toArray(Option.flatMap(Sheet.enclosingFunction(node), Sheet.signature)).flatMap((definition) => {
                    const syntax = definition.getReturnType();
                    const value = Value.parsed(node);
                    return mismatch(lexer, syntax, value.nodes)
                        ? [{ node, message: 'functionReturnType' as const, args: [definition.getName(), syntax] as const, span: value.at({ start: 0, end: value.source.length }) }]
                        : [];
                }),
            ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
