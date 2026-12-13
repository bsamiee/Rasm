import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImmediatelyInvokedFunction = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a function called where it is written', recommended: 'recommended' },
        messages: { invoked: 'The function runs where it is written, bind its steps in the enclosing body' },
    },
    create: (context) => ({
        CallExpression: (node) => {
            const callee = Nodes.unwrap(node.callee);
            if (Nodes.isCallable(callee) && !callee.generator) {
                context.report({ node, messageId: 'invoked' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImmediatelyInvokedFunction };
