import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension, isTokenIdent } from '@csstools/css-tokenizer';
import { Array } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENT_UNIT = /^(?:r?(?:em|ex|cap|ch|ic|lh)|cq(?:[whib]|min|max))$/iu;
const KEYWORD = /^[a-z-]+$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireTypedProperty = LintRule.make(import.meta.url, {
    messages: {
        untyped: (prop: string, context: string) => `Use an interpolable @property or allow-discrete to transition "${prop}" in ${context}`,
        dependentInitialValue: (token: string, prop: string) => `Invalid @property "${prop}" initial-value "${token}": must be computationally independent`,
        invalidSyntax: (prop: string, syntax: string) => `Invalid @property "${prop}" syntax "${syntax}"`,
        mismatchedInitialValue: (prop: string, syntax: string) => `Initial value of @property "${prop}" does not match "${syntax}"`,
    },
    options: { registeredProperties: LintRule.Patterns },
    check: ({ sheet, registry, lexer, options, found }) => {
        const isReserved = (ident: string): boolean => KEYWORD.test(ident) && (lexer.matchType('custom-ident', ident).error?.name === 'SyntaxMatchError' || lexer.matchProperty('all', ident).error === null);
        return [
            ...sheet.at('property').flatMap((property) =>
                Array.fromOption(Sheet.registration(property)).flatMap(({ names: [name], initialValue, syntax }) => {
                    const type = syntax?.text ?? '*';
                    const reserved = Value.parse(type).some((term) => isTokenNode(term) && isTokenIdent(term.value) && isReserved(term.value[4].value));
                    const malformed = syntax?.value !== undefined && lexer.matchType('type()', `type(${type})`).error !== null;
                    const { value = Value.of(property), nodes = [] } = reserved || malformed ? {} : (initialValue ?? {});
                    const dependent = Value.collect(nodes, (item) => {
                        const reference = Value.isCall('var')(item);
                        const relative = type !== '*' && isTokenNode(item) && isTokenDimension(item.value) && DEPENDENT_UNIT.test(item.value[4].unit);
                        return { emit: relative || (reference && value.node === property) ? [item] : [], recurse: !reference && isFunctionNode(item) };
                    });
                    const mismatched = initialValue !== undefined && !reserved && !malformed && dependent.length === 0 && Value.mismatches(lexer, type, nodes);
                    const end = { start: value.source.length, end: value.source.length };
                    return name === undefined
                        ? []
                        : [
                              ...(reserved && syntax?.value !== undefined ? [found('invalidSyntax', syntax.value.at({ start: 0, end: syntax.value.source.length }), name, type)] : []),
                              ...(mismatched ? [found('mismatchedInitialValue', value.at(nodes.length === 0 ? end : Value.span([...nodes])), name, type)] : []),
                              ...dependent.map((part) => found('dependentInitialValue', value.at(Value.span(part)), part.toString(), name)),
                          ];
                }),
            ),
            ...[...new Set(sheet.declared('transition', 'transition-property').flatMap(({ parent }) => Array.fromNullishOr(parent)))]
                .flatMap((container) => Sheet.transitions(Sheet.declarations(container)))
                .flatMap(({ value, tokens }) =>
                    tokens.flatMap((token) => Array.fromOption(Value.dashed(token))).flatMap(({ name, span }) => (options.registeredProperties(name) || registry.typedProperties.has(name) ? [] : [found('untyped', value.at(span), name, value.node.type === 'decl' ? value.node.prop : value.node.name)])),
                ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireTypedProperty };
