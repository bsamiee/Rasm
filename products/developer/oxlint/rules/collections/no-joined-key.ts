import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedKey = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report compound keys built by joining parts with NUL', recommended: 'recommended' },
        messages: {
            joined: 'Parts joined by NUL stand for a compound key, key a `HashMap` by the parts themselves or nest one `Map` in another',
        },
    },
    create: (context) => ({
        Literal: (node) => {
            if (Nodes.isLiteral(node, '\0') && node.parent.type === 'CallExpression' && Nodes.key(node.parent.callee) === 'join') {
                context.report({ node: node.parent, messageId: 'joined' });
            }
        },
        TemplateLiteral: (node) => {
            if (node.quasis.slice(1, -1).some(({ value }) => value.cooked === '\0')) {
                context.report({ node, messageId: 'joined' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedKey };
