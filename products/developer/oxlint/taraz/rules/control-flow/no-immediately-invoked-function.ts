import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImmediatelyInvokedFunction = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a function called where it is written',
    messages: { invoked: 'The function runs where it is written, bind its steps in the enclosing body' },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const called = Nodes.unwrap(node.callee);
            const body = Nodes.isCallable(called) && !called.async && !called.generator && !node.optional ? (called.body ?? undefined) : undefined;
            const last = body?.type === 'BlockStatement' ? body.body.at(-1) : undefined;
            const hasOwnScope =
                body?.type === 'BlockStatement' &&
                Nodes.has(sourceCode, body, {
                    matches: (local) => (local.type === 'ReturnStatement' && local !== last) || (local.type === 'VariableDeclaration' && (local.kind === 'using' || local.kind === 'await using')),
                    enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child),
                });
            const ownsInvocation =
                body !== undefined &&
                called.type === 'FunctionExpression' &&
                (sourceCode.getDeclaredVariables(called).some(({ defs, references }) => references.length > 0 && defs.some(({ type }) => type === 'FunctionName')) ||
                    Nodes.has(sourceCode, body, {
                        matches: (local) => local.type === 'ThisExpression' || (local.type === 'Identifier' && local.name === 'arguments') || (local.type === 'MetaProperty' && local.meta.name === 'new'),
                        enters: (child) => (!Nodes.isCallable(child) || child.type === 'ArrowFunctionExpression') && !Nodes.isClass(child),
                    }));
            const { parent } = node;
            const declaration = parent.type === 'VariableDeclarator' && parent.init === node && parent.parent.type === 'VariableDeclaration' && parent.parent.declarations.length === 1 ? parent.parent : undefined;
            const statement = parent.type === 'ExpressionStatement' || parent.type === 'ReturnStatement' ? parent : declaration;
            const owner = statement?.parent.type === 'ExportNamedDeclaration' ? statement.parent.parent : statement?.parent;
            const canBind = owner?.type === 'BlockStatement' || owner?.type === 'Program' || owner?.type === 'StaticBlock';
            const expression = Nodes.returned(called);
            const substitute = expression !== undefined && node.arguments.length === 0 && Nodes.isCallable(called) && called.params.length === 0;
            const directEval =
                body !== undefined &&
                Nodes.has(sourceCode, body, {
                    matches: (local) => local.type === 'CallExpression' && Scopes.isGlobal(sourceCode, local.callee, 'eval'),
                    enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child),
                });
            return body !== undefined && !hasOwnScope && !ownsInvocation && !directEval && (substitute || canBind) ? [{ node, messageId: 'invoked' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImmediatelyInvokedFunction };
