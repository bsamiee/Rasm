import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPackedBinding = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an array literal destructured only to bind its elements at once',
    messages: {
        packed: 'The array only groups {{count}} separate values. Bind them directly while preserving when each expression runs',
        dropped: 'The array evaluates {{count}} values and binds {{bound}}. Make the discarded evaluations explicit',
    },
    check: {
        'VariableDeclarator[id.type="ArrayPattern"]': (node: ESTree.VariableDeclarator & { readonly id: ESTree.ArrayPattern }) => {
            const { id, init } = node;
            const values = init === null ? undefined : Nodes.unwrap(init);
            const bound = id.elements.filter((element) => element !== null).length;
            return values?.type === 'ArrayExpression' &&
                bound > 0 &&
                (id.typeAnnotation ?? null) === null &&
                id.elements.length <= values.elements.length &&
                id.elements.every((element) => element === null || element.type === 'Identifier') &&
                values.elements.every((element) => element !== null && element.type !== 'SpreadElement')
                ? [{ node, messageId: bound < values.elements.length ? 'dropped' : 'packed', data: { count: values.elements.length, bound } }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPackedBinding };
