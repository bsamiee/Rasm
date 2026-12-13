import { type FunctionNode, isTokenNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent, isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Record } from 'effect';
import { type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENT_UNIT = /^(?:r?(?:em|ex|cap|ch|ic|lh)|cq(?:[whib]|min|max))$/iu;
const KEYWORD = /^[a-z-]+$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = LintRule.make(import.meta.url, {
    messages: {
        untyped: (prop: string, context: string) => `Custom property "${prop}" used in ${context} requires a typed @property registration (syntax !== "*")`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
        invalidSyntax: (prop: string, syntax: string) => `Invalid @property "${prop}" syntax "${syntax}"`,
        mismatchedInitialValue: (prop: string, syntax: string) => `Initial value of @property "${prop}" does not match "${syntax}"`,
    },
    options: { registeredProperties: LintRule.Patterns },
    check: ({ result, sheet, resolved, options }) => {
        const lexer = Value.lexer(result);
        const isTyped = (name: string): boolean => options.registeredProperties(name) || resolved.registered.get(name) === true;
        const untyped =
            (node: Declaration, context: string) =>
            ({ name, span }: Parameters<Parameters<typeof Value.reads>[1]['property']>[0]) =>
                isTyped(name) ? [] : [{ node, message: 'untyped' as const, args: [name, context] as const, span: Value.at(node, span) }];
        return [
            ...sheet.atRules
                .values()
                .filter(Sheet.at('property'))
                .flatMap((property) =>
                    Option.toArray(Sheet.registration(property)).flatMap(({ names: [name], initialValue, syntax: descriptor }) => {
                        const type = descriptor?.text ?? '*';
                        const invalid =
                            name !== undefined &&
                            descriptor?.node !== undefined &&
                            Option.exists(
                                lexer,
                                (grammar) =>
                                    (grammar.getType('type()') !== null && grammar.matchType('type()', `type(${type})`).error !== null) ||
                                    Value.parse(type).some((term) => {
                                        const ident = isTokenNode(term) && isTokenIdent(term.value) ? term.value[4].value : '';
                                        return KEYWORD.test(ident) && (grammar.matchType('custom-ident', ident).error?.name === 'SyntaxMatchError' || grammar.matchProperty('all', ident).error === null);
                                    }),
                            )
                                ? [{ node: descriptor.node, message: 'invalidSyntax' as const, args: [name, type] as const, span: Value.at(descriptor.node, { start: 0, end: descriptor.node.value.length }) }]
                                : [];
                        return [
                            ...invalid,
                            ...(name === undefined || invalid.length > 0
                                ? []
                                : Option.toArray(initialValue).flatMap((value) => {
                                      const dependent = Value.collect<TokenNode | FunctionNode>(value.nodes, (item) =>
                                          Value.match(item, {
                                              onFunction: (fn) => (Value.isCall('var')(fn) ? { recurse: false, emit: value.node === property ? [fn] : [] } : {}),
                                              onToken: (token) => (type !== '*' && isTokenDimension(token.value) && DEPENDENT_UNIT.test(token.value[4].unit) ? { emit: [token] } : {}),
                                              onOther: () => ({}),
                                          }),
                                      );
                                      const mismatch = dependent.length === 0 && Option.exists(lexer, (grammar) => Value.mismatches(grammar, type, value.nodes));
                                      return [
                                          ...(mismatch ? [{ node: value.node, message: 'mismatchedInitialValue' as const, args: [name, type] as const, span: value.at(value.nodes.length === 0 ? { start: value.source.length, end: value.source.length } : Value.span([...value.nodes])) }] : []),
                                          ...dependent.map((part) => ({ node: value.node, message: 'dependentInitialValue' as const, args: [part.toString(), name] as const, span: value.at(Value.span(part)) })),
                                      ];
                                  })),
                        ];
                    }),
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
