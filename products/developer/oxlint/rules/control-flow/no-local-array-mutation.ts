import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUTATORS = new Set(['pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLocalArrayMutation = defineRule({
    meta: {
        type: 'suggestion',
        messages: {
            mutation: '`.{{method}}()` mutates a local array in place, build the array with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a fold',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            CallExpression: (node) => {
                const method = node.callee.type === 'MemberExpression' ? Nodes.key(node.callee) : undefined;
                if (method === undefined || !MUTATORS.has(method) || node.callee.type !== 'MemberExpression' || node.callee.object.type !== 'Identifier') {
                    return;
                }
                const definition = Scopes.definition(Scopes.resolve(sourceCode, node.callee.object));
                if (definition?.type !== 'Variable' || definition.node.type !== 'VariableDeclarator' || definition.node.init === null) {
                    return;
                }
                const init = Nodes.unwrap(definition.node.init);
                if (init.type === 'ArrayExpression' || (init.type === 'NewExpression' && init.callee.type === 'Identifier' && init.callee.name === 'Array')) {
                    context.report({ node, messageId: 'mutation', data: { method } });
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLocalArrayMutation };
