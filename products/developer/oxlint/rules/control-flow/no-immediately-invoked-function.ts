import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVOKERS = new Set(['apply', 'call']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImmediatelyInvokedFunction = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a function called where it is written',
    messages: { invoked: 'The function runs where it is written, bind its steps in the enclosing body' },
    check: {
        CallExpression: (node) => {
            const callee = Nodes.unwrap(node.callee);
            const invoked = callee.type === 'MemberExpression' && INVOKERS.has(Nodes.key(callee) ?? '') ? Nodes.unwrap(callee.object) : callee;
            return Nodes.isCallable(invoked) && !invoked.generator ? [{ node, messageId: 'invoked' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImmediatelyInvokedFunction };
