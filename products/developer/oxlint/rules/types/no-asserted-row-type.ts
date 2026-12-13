import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAssertedRowType = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report SQL row types asserted with a type argument',
    messages: { asserted: 'The row type is never checked against the query, decode rows with `SqlSchema.findAll`, `findOne`, `findOneOption`, or `findNonEmpty`' },
    check: {
        TSTypeParameterInstantiation: (node) => (node.parent.type === 'CallExpression' && node.parent.callee.type === 'MemberExpression' && Nodes.key(node.parent.callee) === 'unsafe' ? [{ node, messageId: 'asserted' }] : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAssertedRowType };
