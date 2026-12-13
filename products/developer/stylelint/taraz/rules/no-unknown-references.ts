import { type ComponentValue, isFunctionNode, isSimpleBlockNode, isWhiteSpaceOrCommentNode, parseListOfComponentValues, stringify } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Array, Match, Number, Option, Result, pipe } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPAQUE = new Set(['attr', 'url']);
const ReferenceOptions = { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns };

// --- [OPERATIONS] ----------------------------------------------------------------------

const mayReference = (text: string): boolean => text.includes('--') || text.includes('\\');

const mismatch = (lexer: ReturnType<typeof Value.lexer>, syntax: string, value: readonly ComponentValue[]): boolean =>
    syntax !== '*' &&
    value.some((node) => !isWhiteSpaceOrCommentNode(node)) &&
    value.every((node) => !isSimpleBlockNode(node) && (!isFunctionNode(node) || Option.isSome(Value.color(node)))) &&
    Option.exists(lexer, (grammar) =>
        Result.try(() => {
            const text = stringify([[...value]]);
            const { error } = grammar.match(syntax, text);
            return error?.name === 'SyntaxMatchError' && 'rawMessage' in error && error.rawMessage === 'Mismatch' && grammar.matchProperty('all', text).error !== null;
        }).pipe(Result.getOrElse(() => false)),
    );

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

type Finding = {
    [Message in keyof typeof messages]: {
        readonly node: AtRule | Declaration;
        readonly message: Message;
        readonly args: Readonly<Parameters<(typeof messages)[Message]>>;
        readonly span: ReturnType<typeof Value.span>;
    };
}[keyof typeof messages];

const references = (
    {
        resolved,
        options,
        lexer,
    }: {
        readonly resolved: ReturnType<typeof Sheet.resolve>;
        readonly options: { readonly [Field in keyof typeof ReferenceOptions]: (typeof ReferenceOptions)[Field]['Type'] };
        readonly lexer: ReturnType<typeof Value.lexer>;
    },
    { node, nodes, kind, locals }: { readonly node: AtRule | Declaration; readonly nodes: readonly ComponentValue[]; readonly kind: 'var' | 'style'; readonly locals: ReadonlySet<string> | undefined },
): readonly Finding[] => [
    ...Value.reads(nodes, { kind })
        .filter(({ name }) => !resolved.hasCustomProperty(name) && !options.ignoreCustomProperties(name) && locals?.has(name) !== true)
        .map(({ name, span }) => ({ node, message: 'customProperty' as const, args: [name] as const, span: Value.at(node, span) })),
    ...Value.collect<Finding>(nodes, (item) => {
        const name = isFunctionNode(item) ? item.getName() : '';
        return isFunctionNode(item) && name.startsWith('--') && !options.ignoreFunctions(name)
            ? pipe(item, (fn) => {
                  const definitions = resolved.functions.get(name);
                  const parsed = definitions === undefined ? false : parseDashedFunctionArguments(fn.value);
                  const args = parsed === false ? [] : parsed;
                  const ranges = definitions?.map((definition) => ({ definition, minimum: 1 + definition.parameters.findLastIndex(({ colon }) => colon === null), maximum: definition.parameters.length })) ?? [];
                  const eligible = ranges.filter((range) => Number.between(args.length, range));
                  const invalid = eligible.map(({ definition }) =>
                      Array.zip(args, definition.parameters).flatMap(([argument, parameter]) => {
                          const syntax = parameter.getParameterType();
                          return mismatch(lexer, syntax, argument) ? [{ node, message: 'functionArgumentType' as const, args: [name, parameter.getName(), syntax] as const, span: Value.at(node, Value.span(argument)) }] : [];
                      }),
                  );
                  return Match.value({ parsed, count: eligible.length, known: definitions !== undefined }).pipe(
                      Match.withReturnType<{ readonly emit?: readonly Finding[]; readonly recurse?: boolean }>(),
                      Match.when({ known: false }, () => ({ emit: [{ node, message: 'function', args: [name], span: Value.at(node, Value.span(item)) }] })),
                      Match.when({ parsed: false }, () => ({ emit: [{ node, message: 'functionArguments', args: [name], span: Value.at(node, Value.span(item)) }] })),
                      Match.when({ count: 0 }, () => ({
                          emit: [
                              {
                                  node,
                                  message: 'functionArity',
                                  args: [name, args.length, Array.dedupe(ranges.map(({ minimum, maximum }) => (minimum === maximum ? String(minimum) : `${minimum}..${maximum}`))).join(' or ')],
                                  span: Value.at(node, Value.span(item)),
                              },
                          ],
                      })),
                      Match.when({ count: 1 }, () => ({ emit: invalid[0] ?? [] })),
                      Match.orElse(() => ({ emit: invalid.some(Array.isReadonlyArrayEmpty) ? [] : [{ node, message: 'functionSignature', args: [name], span: Value.at(node, Value.span(item)) }] })),
                  );
              })
            : { recurse: !OPAQUE.has(name.toLowerCase()) };
    }),
];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownReferences = LintRule.make({
    name: 'no-unknown-references',
    messages,
    options: ReferenceOptions,
    compile: (options) => options,
    check: ({ result, sheet, resolved, options }) => {
        const lexer = Value.lexer(result);
        const scopes = new WeakMap<AtRule, ReadonlySet<string>>();
        const context = { resolved, options, lexer };
        return [
            ...[
                ...sheet.declarations
                    .values()
                    .filter(({ value }) => mayReference(value))
                    .map((node) => ({ node, kind: 'var' as const })),
                ...sheet.atRules
                    .values()
                    .filter(Sheet.at('container'))
                    .filter(({ params }) => mayReference(params))
                    .map((node) => ({ node, kind: 'style' as const })),
            ].flatMap(({ node, kind }) =>
                references(context, {
                    node,
                    nodes: Value.of(node),
                    kind,
                    locals: Sheet.enclosingFunction(node).pipe(
                        Option.map((owner) => scopes.getOrInsertComputed(owner, Sheet.functionScope)),
                        Option.getOrUndefined,
                    ),
                }),
            ),
            ...sheet
                .mediaFeatures()
                .filter(({ feature }) => feature.getName().startsWith('--') && !resolved.hasCustomMedia(feature.getName()) && !options.ignoreCustomMedia(feature.getName()))
                .map(({ node, feature }) => {
                    const token = feature.getNameToken();
                    return { node, message: 'customMedia' as const, args: [feature.getName()] as const, span: Value.at(node, { start: token[2], end: token[3] + 1 }) };
                }),
            ...sheet.atRules.filter(Sheet.at('function')).flatMap((node) =>
                Option.toArray(Sheet.signature(node)).flatMap((definition) => {
                    const parameters = new Set(definition.parameters.map((parameter) => parameter.getName()));
                    return definition.parameters.flatMap((parameter) => {
                        const parsed = parseDashedFunctionArguments(parseListOfComponentValues(parameter.defaultValue));
                        const value = parsed === false ? [] : (parsed[0] ?? []);
                        const syntax = parameter.getParameterType();
                        return [
                            ...references(context, { node, nodes: value, kind: 'var', locals: parameters }),
                            ...(mismatch(lexer, syntax, value) ? [{ node, message: 'functionDefaultType' as const, args: [definition.getName(), parameter.getName(), syntax] as const, span: Value.at(node, Value.span(parameter)) }] : []),
                        ];
                    });
                }),
            ),
            ...sheet.declarations
                .filter((node) => node.prop.toLowerCase() === 'result')
                .flatMap((node) =>
                    Sheet.enclosingFunction(node)
                        .pipe(Option.flatMap(Sheet.signature), Option.toArray)
                        .flatMap((definition) => {
                            const syntax = definition.getReturnType();
                            const value = Value.parsed(node);
                            return mismatch(lexer, syntax, value.nodes) ? [{ node, message: 'functionReturnType' as const, args: [definition.getName(), syntax] as const, span: value.at({ start: 0, end: value.source.length }) }] : [];
                        }),
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
