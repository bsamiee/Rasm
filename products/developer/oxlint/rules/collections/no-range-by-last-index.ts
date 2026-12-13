import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRangeByLastIndex = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report `Array.range(0, n - 1)`, which yields `[0]` for an empty list', recommended: 'recommended' },
        messages: {
            range: '`Array.range` holds at least one element, so an empty list gives `[0]`, use `Array.makeBy` on a length known to be positive or `globalThis.Array.from({ length })`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['range'] })
                    .flatMap(({ parent }) => (parent?.type === 'CallExpression' ? [parent] : []))
                    .filter(({ arguments: [first, last] }) => Nodes.isLiteral(first, 0) && last?.type === 'BinaryExpression' && last.operator === '-' && Nodes.isLiteral(last.right, 1))
                    .forEach((node) => context.report({ node, messageId: 'range' })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRangeByLastIndex };
