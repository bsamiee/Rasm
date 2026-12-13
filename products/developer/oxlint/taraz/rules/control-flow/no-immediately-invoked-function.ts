import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImmediatelyInvokedFunction = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a function called where it is written',
    messages: { invoked: 'The function runs where it is written, bind its steps in the enclosing body' },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const called = Nodes.unwrap(node.callee);
            const body = Nodes.isCallable(called) && !called.async && !called.generator ? (called.body ?? undefined) : undefined;
            const last = body?.type === 'BlockStatement' ? body.body.at(-1) : undefined;
            const scoped =
                body !== undefined &&
                Nodes.has(sourceCode, body, {
                    matches: (local) =>
                        (local.type === 'ReturnStatement' && local !== last) ||
                        (local.type === 'VariableDeclaration' && (local.kind === 'using' || local.kind === 'await using')) ||
                        (called.type === 'FunctionExpression' && (local.type === 'ThisExpression' || (local.type === 'Identifier' && local.name === 'arguments') || (local.type === 'MetaProperty' && local.meta.name === 'new'))),
                    enters: (child) => !Nodes.isCallable(child) || child.type === 'ArrowFunctionExpression',
                });
            return body !== undefined && !scoped ? [{ node, messageId: 'invoked' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImmediatelyInvokedFunction };
