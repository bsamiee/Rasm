import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced']);
const BUILDERS = new Set(['from', 'of']);
const isConstruction = Nodes.is('CallExpression', 'NewExpression');

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLocalArrayMutation = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report in-place mutation of a locally built array',
    messages: {
        mutation: '`.{{method}}()` mutates a local array in place, build the array with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a fold',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const { callee } = node;
            const method = callee.type === 'MemberExpression' && callee.object.type === 'Identifier' ? Nodes.key(callee) : undefined;
            const definition = method !== undefined && MUTATORS.has(method) && callee.type === 'MemberExpression' ? Scopes.definition(Scopes.resolve(sourceCode, callee.object)) : undefined;
            const init = definition?.node.type === 'VariableDeclarator' && definition.node.init !== null ? Nodes.unwrap(definition.node.init) : undefined;
            const built = isConstruction(init) ? init.callee : undefined;
            const builder = built?.type === 'MemberExpression' ? (Nodes.key(built) ?? '') : '';
            const owner = built?.type === 'MemberExpression' ? built.object : built;
            const isArray = owner?.type === 'Identifier' && owner.name === 'Array' && (owner === built || BUILDERS.has(builder));
            const isBuilt = init?.type === 'ArrayExpression' || isArray || COPIES.has(builder);
            return method !== undefined && isBuilt ? [{ node, messageId: 'mutation', data: { method } }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLocalArrayMutation };
