import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEvalWorker = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a worker built from source text', recommended: 'recommended' },
        messages: {
            evaluated: 'Worker source held in a string is never checked or bundled, pass the worker module as a URL',
        },
    },
    create: (context) => ({
        NewExpression: (node) => {
            const evaluated = Nodes.property(node.arguments[1], 'eval');
            const name = node.callee.type === 'Identifier' ? node.callee.name : Nodes.key(node.callee);
            if (name === 'Worker' && evaluated !== undefined && context.sourceCode.getText(evaluated) !== 'false') {
                context.report({ node, messageId: 'evaluated' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEvalWorker };
