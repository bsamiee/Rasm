import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const PRODUCER_METHODS = new Set(['map', 'slice']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractMutation = (sourceCode: SourceCode, node: ESTree.CallExpression): readonly { readonly node: ESTree.CallExpression; readonly method: string }[] => {
    const method = node.callee.type === 'MemberExpression' && node.callee.object.type === 'Identifier' ? Nodes.key(node.callee) : undefined;
    const definition = method !== undefined && MUTATORS.has(method) && node.callee.type === 'MemberExpression' ? Scopes.definition(Scopes.resolve(sourceCode, node.callee.object)) : undefined;
    const init = definition?.type === 'Variable' && definition.node.type === 'VariableDeclarator' && definition.node.init !== null ? Nodes.unwrap(definition.node.init) : undefined;
    const isLocalArray =
        init !== undefined &&
        (init.type === 'ArrayExpression' ||
            (init.type === 'NewExpression' && init.callee.type === 'Identifier' && init.callee.name === 'Array') ||
            (init.type === 'CallExpression' && init.callee.type === 'MemberExpression' && ((init.callee.object.type === 'Identifier' && init.callee.object.name === 'Array' && Nodes.key(init.callee) === 'from') || PRODUCER_METHODS.has(Nodes.key(init.callee) ?? ''))));
    return method !== undefined && isLocalArray ? [{ node, method }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLocalArrayMutation = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report in-place mutation of a locally built array', recommended: 'strict' },
        messages: {
            mutation: '`.{{method}}()` mutates a local array in place, build the array with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a fold',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            CallExpression: (node) => extractMutation(sourceCode, node).forEach(({ method }) => context.report({ node, messageId: 'mutation', data: { method } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLocalArrayMutation };
