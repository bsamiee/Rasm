import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPackedBinding = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a literal built only to unpack its fields at once',
    messages: {
        packed: 'The literal only groups {{count}} separate values. Bind them directly while preserving when each expression runs',
        dropped: 'The literal evaluates {{count}} values and binds {{bound}}. Make the discarded evaluations explicit',
    },
    check: {
        'VariableDeclarator[id.type=/^(Array|Object)Pattern$/u]': (node: ESTree.VariableDeclarator) => {
            const { id, init } = node;
            const literal = init?.type === 'TSAsExpression' && init.typeAnnotation.type === 'TSTypeReference' && init.typeAnnotation.typeName.type === 'Identifier' && init.typeAnnotation.typeName.name === 'const' ? init.expression : init;
            const tuple =
                id.type === 'ArrayPattern' && literal?.type === 'ArrayExpression' && id.elements.length <= literal.elements.length && id.elements.every((element) => element === null || element.type === 'Identifier') && literal.elements.every((element) => element !== null && element.type !== 'SpreadElement')
                    ? { count: literal.elements.length, bound: id.elements.filter((element) => element !== null).length }
                    : undefined;
            const keys = id.type === 'ObjectPattern' && literal?.type === 'ObjectExpression' && literal.properties.every((property) => property.type === 'Property' && property.kind === 'init' && !property.method) ? new Set(literal.properties.map(Nodes.key)) : undefined;
            const record =
                id.type === 'ObjectPattern' && literal?.type === 'ObjectExpression' && keys?.size === literal.properties.length && !keys.has(undefined) && !keys.has('__proto__') && id.properties.every((property) => property.type === 'Property' && property.value.type === 'Identifier' && keys.has(Nodes.key(property)))
                    ? { count: keys.size, bound: new Set(id.properties.map(Nodes.key)).size }
                    : undefined;
            const data = tuple ?? record;
            return data !== undefined && data.bound > 0 && (id.typeAnnotation ?? null) === null ? [{ node, messageId: data.bound < data.count ? 'dropped' : 'packed', data }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPackedBinding };
