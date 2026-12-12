import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRangeByLastIndex = defineRule({
    meta: {
        type: 'problem',
        messages: {
            range: '`Array.range` holds at least one element, so an empty list gives `[0]`, use `Array.makeBy` on a length known to be positive or `globalThis.Array.from({ length })`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['range'] }).forEach(({ parent }) => {
                    const last = parent?.type === 'CallExpression' ? parent.arguments[1] : undefined;
                    if (parent?.type === 'CallExpression' && Nodes.isLiteral(parent.arguments[0], 0) && last?.type === 'BinaryExpression' && last.operator === '-' && Nodes.isLiteral(last.right, 1)) {
                        context.report({ node: parent, messageId: 'range' });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRangeByLastIndex };
