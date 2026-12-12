import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAssertedRowType = defineRule({
    meta: {
        type: 'problem',
        messages: {
            asserted: 'The row type is never checked against the query, decode rows with `SqlSchema.findAll`, `findOne`, `findOneOption`, or `findNonEmpty`',
        },
    },
    create: (context) => ({
        TSTypeParameterInstantiation: (node) => {
            if (node.parent.type === 'CallExpression' && node.parent.callee.type === 'MemberExpression' && Nodes.key(node.parent.callee) === 'unsafe') {
                context.report({ node, messageId: 'asserted' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAssertedRowType };
