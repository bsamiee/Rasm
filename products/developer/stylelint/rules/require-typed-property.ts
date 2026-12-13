import { isTokenNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenNumeric, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Record } from 'effect';
import { type AtRule, type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENT_UNIT = /^(?:r?(?:em|ex|cap|ch|ic|lh)|(?:[sld]?v|cq)(?:[whib]|min|max))$/iu;
const PERCENTAGE_SYNTAX = /<(?:length-)?percentage>/iu;
const STYLE_RANGE = /style\(.*[<>]/isu;
const TRANSITION = /^transition(?:-property)?$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = LintRule.make({
    name: 'require-typed-property',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@property',
    messages: {
        untyped: (prop: string, context: string) => `Custom property "${prop}" used in ${context} requires a typed @property registration (syntax !== "*")`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
    },
    options: { registeredProperties: LintRule.Patterns },
    compile: (options) => options,
    check: ({ sheet, resolved, options }) => {
        const isTyped = (name: string): boolean => options.registeredProperties(name) || Option.exists(resolved.registration(name), ({ typed }) => typed);
        const untyped =
            (node: AtRule | Declaration, context: string) =>
            ({ name, span }: ReturnType<typeof Value.reads>[number]) =>
                isTyped(name) ? [] : [{ node, message: 'untyped' as const, args: [name, context] as const, span: Value.at(node, span) }];
        return [
            ...Array.fromIterable(sheet.registry.registered.values()).flatMap(({ name, syntax, initialValue, typed }) =>
                (typed ? Option.toArray(initialValue) : []).flatMap((decl) =>
                    Value.collect<TokenNode>(Value.of(decl), (item) =>
                        Value.match(item, {
                            onFunction: (fn) => ({ recurse: !Value.isCall('var')(fn) }),
                            onToken: (token) => ((isTokenDimension(token.value) && DEPENDENT_UNIT.test(token.value[4].unit)) || (isTokenPercentage(token.value) && !Option.exists(syntax, (text) => PERCENTAGE_SYNTAX.test(text))) ? { emit: [token] } : {}),
                            onOther: () => ({}),
                        }),
                    ).map((token) => ({ node: decl, message: 'dependentInitialValue' as const, args: [token.value[1], name] as const, span: Value.at(decl, Value.span(token)) })),
                ),
            ),
            ...[
                ...sheet.declarations.filter((decl) => STYLE_RANGE.test(decl.value)).map((node) => ({ node, context: 'style() range query' })),
                ...sheet.atRules.filter((atRule) => Sheet.at('container')(atRule) && STYLE_RANGE.test(atRule.params)).map((node) => ({ node, context: '@container style() range query' })),
            ].flatMap(({ node, context }) => Value.reads(Value.of(node), { kind: 'style', rangeOnly: true, guarded: true }).flatMap(untyped(node, context))),
            ...sheet.declarations
                .filter((decl) => TRANSITION.test(decl.prop) && decl.value.includes('--') && !(decl.parent !== undefined && Sheet.declarations(decl.parent).some((sibling) => sibling.prop.toLowerCase() === 'transition-behavior' && Value.idents(sibling).has('allow-discrete'))))
                .flatMap((decl) => Value.split(Value.of(decl), 'comma').flatMap((group) => (group.some((item) => Option.contains(Value.ident(item), 'allow-discrete')) ? [] : Array.filterMap(group, Filter.fromPredicateOption(Value.dashed)).flatMap(untyped(decl, decl.prop))))),
            ...sheet.atRules
                .filter(Sheet.isKeyframes)
                .flatMap((atRule) =>
                    Record.values(
                        Array.groupBy(
                            (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule).flatMap((stop) => Sheet.declarations(stop).filter((decl) => decl.prop.startsWith('--'))),
                            (decl) => decl.prop,
                        ),
                    ),
                )
                .flatMap((decls) =>
                    !isTyped(decls[0].prop) && new Set(decls.map((decl) => decl.value.trim())).size >= 2 && decls.some((decl) => Value.of(decl).some((item) => Option.isSome(Value.color(item)) || (isTokenNode(item) && isTokenNumeric(item.value))))
                        ? [{ node: decls[0], message: 'untyped' as const, args: [decls[0].prop, '@keyframes'] as const, span: { start: 0, end: decls[0].prop.length } }]
                        : [],
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireTypedProperty };
