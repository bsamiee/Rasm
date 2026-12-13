import { isTokenNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Record } from 'effect';
import { type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENT_UNIT = /^(?:r?(?:em|ex|cap|ch|ic|lh)|cq(?:[whib]|min|max))$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = LintRule.make(import.meta.url, {
    messages: {
        untyped: (prop: string, context: string) => `Custom property "${prop}" used in ${context} requires a typed @property registration (syntax !== "*")`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
    },
    options: { registeredProperties: LintRule.Patterns },
    check: ({ sheet, resolved, options }) => {
        const isTyped = (name: string): boolean => options.registeredProperties(name) || Option.exists(resolved.registration(name), ({ typed }) => typed);
        const untyped =
            (node: Declaration, context: string) =>
            ({ name, span }: Parameters<Parameters<typeof Value.reads>[1]['property']>[0]) =>
                isTyped(name) ? [] : [{ node, message: 'untyped' as const, args: [name, context] as const, span: Value.at(node, span) }];
        return [
            ...sheet.registry.registered.entries().flatMap(([name, { initialValue, typed }]) =>
                (typed ? Option.toArray(initialValue) : []).flatMap((value) =>
                    Value.collect<TokenNode>(value.nodes, (item) =>
                        Value.match(item, {
                            onFunction: (fn) => ({ recurse: !Value.isCall('var')(fn) }),
                            onToken: (token) => (isTokenDimension(token.value) && DEPENDENT_UNIT.test(token.value[4].unit) ? { emit: [token] } : {}),
                            onOther: () => ({}),
                        }),
                    ).map((token) => ({ node: value.node, message: 'dependentInitialValue' as const, args: [token.value[1], name] as const, span: value.at(Value.span(token)) })),
                ),
            ),
            ...sheet.containers.flatMap((container) => Sheet.transitions(Sheet.declarations(container))).flatMap(({ node, tokens, mayAllowDiscrete }) => (mayAllowDiscrete ? [] : Array.filterMap(tokens, Filter.fromPredicateOption(Value.dashed)).flatMap(untyped(node, node.prop)))),
            ...sheet.atRules
                .filter(Sheet.isKeyframes)
                .flatMap((atRule) =>
                    Record.values(
                        Array.groupBy(
                            (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((stop) => Sheet.declarations(stop).flatMap((decl) => Option.toArray(Sheet.customProperty(decl)).map((name) => ({ decl, name })))),
                            ({ name }) => name,
                        ),
                    ),
                )
                .flatMap((entries) =>
                    !isTyped(entries[0].name) && new Set(entries.map(({ decl }) => decl.value.trim())).size >= 2 && entries.some(({ decl }) => Value.of(decl).some((item) => Option.isSome(Value.color(item)) || (isTokenNode(item) && isTokenNumeric(item.value))))
                        ? [{ node: entries[0].decl, message: 'untyped' as const, args: [entries[0].name, '@keyframes'] as const, span: { start: 0, end: entries[0].decl.prop.length } }]
                        : [],
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireTypedProperty };
