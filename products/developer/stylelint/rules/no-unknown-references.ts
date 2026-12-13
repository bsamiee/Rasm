import type { FunctionNode } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Array, Number, Option } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPAQUE = new Set(['attr', 'url']);
const SKIP = { recurse: false } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const call = (node: AtRule | Declaration, fn: FunctionNode, resolved: ReturnType<typeof Sheet.resolve>) => {
    const name = fn.getName();
    const span = Value.at(node, Value.span(fn));
    return Option.match(resolved.signature(name), {
        onNone: () => [{ node, message: 'function' as const, args: [name] as const, span }],
        onSome: ({ minArgs, maxArgs }) => {
            const parsed = Value.significant(fn.value).length === 0 ? [] : parseDashedFunctionArguments([...fn.value]);
            return parsed === false
                ? [{ node, message: 'functionArguments' as const, args: [name] as const, span }]
                : Number.between(parsed.length, { minimum: minArgs, maximum: maxArgs })
                  ? []
                  : [{ node, message: 'functionArity' as const, args: [name, parsed.length, minArgs === maxArgs ? `${minArgs}` : `${minArgs}..${maxArgs}`] as const, span }];
        },
    });
};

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
        ...[
            ...sheet.declarations.filter((decl) => decl.value.includes('--')).map((node) => ({ node, kind: 'var' as const })),
            ...sheet.atRules.filter((atRule) => Sheet.at('container')(atRule) && atRule.params.includes('--')).map((node) => ({ node, kind: 'style' as const })),
        ].flatMap(({ node, kind }) => {
            const nodes = Value.of(node);
            const unknown = Value.reads(nodes, { kind }).filter(({ name }) => !resolved.hasCustomProperty(name) && !options.ignoreCustomProperties(name));
            const scope = Array.isReadonlyArrayNonEmpty(unknown) ? Sheet.functionScope(node) : new Set<string>();
            return [
                ...unknown.filter(({ name }) => !scope.has(name)).map(({ name, span }) => ({ node, message: 'customProperty' as const, args: [name] as const, span: Value.at(node, span) })),
                ...Value.collect<ReturnType<typeof call>[number]>(nodes, (item) =>
                    Value.match(item, {
                        onFunction: (fn) => (OPAQUE.has(fn.getName().toLowerCase()) ? SKIP : fn.getName().startsWith('--') && !options.ignoreFunctions(fn.getName()) ? { emit: call(node, fn, resolved) } : {}),
                        onOther: () => ({}),
                    }),
                ),
            ];
        }),
        ...sheet.mediaFeatures().flatMap(({ node, feature }) => {
            const name = feature.getName();
            const [, , start, end] = feature.getNameToken();
            return name.startsWith('--') && !resolved.hasCustomMedia(name) && !options.ignoreCustomMedia(name) ? [{ node, message: 'customMedia' as const, args: [name] as const, span: Value.at(node, { start, end: end + 1 }) }] : [];
        }),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownReferences };
