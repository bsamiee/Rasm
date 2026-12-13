import { type ComponentValue, type FunctionNode, isFunctionNode } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Array, Number, Option, pipe } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPAQUE = new Set(['attr', 'url']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const call = (node: AtRule | Declaration, fn: FunctionNode, resolved: ReturnType<typeof Sheet.resolve>) =>
    pipe({ name: fn.getName(), span: Value.at(node, Value.span(fn)) }, ({ name, span }) =>
        Option.match(resolved.signature(name), {
            onNone: () => [{ node, message: 'function' as const, args: [name] as const, span }],
            onSome: ({ minArgs, maxArgs }) =>
                Option.match(
                    Option.liftPredicate(Value.significant(fn.value).length === 0 ? [] : parseDashedFunctionArguments([...fn.value]), (parsed): parsed is ComponentValue[][] => parsed !== false),
                    {
                        onNone: () => [{ node, message: 'functionArguments' as const, args: [name] as const, span }],
                        onSome: ({ length }) => (Number.between(length, { minimum: minArgs, maximum: maxArgs }) ? [] : [{ node, message: 'functionArity' as const, args: [name, length, minArgs === maxArgs ? `${minArgs}` : `${minArgs}..${maxArgs}`] as const, span }]),
                    },
                ),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownReferences = LintRule.make({
    name: 'no-unknown-references',
    url: 'https://drafts.csswg.org/css-variables-2/#using-variables',
    messages: {
        customProperty: (prop: string) => `Unexpected unknown custom property "${prop}"`,
        customMedia: (name: string) => `Unexpected unknown custom media query "${name}"`,
        function: (name: string) => `Unexpected unknown custom function "${name}()"`,
        functionArity: (name: string, actual: number, expected: string) => `Custom function "${name}()" expects ${expected} argument(s), received ${actual}`,
        functionArguments: (name: string) => `Custom function "${name}()" has malformed arguments`,
    },
    options: { ignoreCustomProperties: LintRule.Patterns, ignoreCustomMedia: LintRule.Patterns, ignoreFunctions: LintRule.Patterns },
    compile: (options) => options,
    check: ({ sheet, resolved, options }) => [
        ...[...sheet.declarations.filter((decl) => decl.value.includes('--')).map((node) => ({ node, kind: 'var' as const })), ...sheet.atRules.filter((atRule) => Sheet.at('container')(atRule) && atRule.params.includes('--')).map((node) => ({ node, kind: 'style' as const }))].flatMap(({ node, kind }) => [
            ...Array.match(
                Value.reads(Value.of(node), { kind }).filter(({ name }) => !resolved.hasCustomProperty(name) && !options.ignoreCustomProperties(name)),
                {
                    onEmpty: Array.empty,
                    onNonEmpty: (unknown) => pipe(Sheet.functionScope(node), (scope) => unknown.filter(({ name }) => !scope.has(name))).map(({ name, span }) => ({ node, message: 'customProperty' as const, args: [name] as const, span: Value.at(node, span) })),
                },
            ),
            ...Value.collect<ReturnType<typeof call>[number]>(Value.of(node), (item) => ({
                emit: isFunctionNode(item) && item.getName().startsWith('--') && !options.ignoreFunctions(item.getName()) ? call(node, item, resolved) : [],
                recurse: !(isFunctionNode(item) && OPAQUE.has(item.getName().toLowerCase())),
            })),
        ]),
        ...sheet
            .mediaFeatures()
            .filter(({ feature }) => feature.getName().startsWith('--') && !resolved.hasCustomMedia(feature.getName()) && !options.ignoreCustomMedia(feature.getName()))
            .map(({ node, feature }) => ({ node, message: 'customMedia' as const, args: [feature.getName()] as const, span: Value.at(node, Value.span(feature.feature.name.name)) })),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
