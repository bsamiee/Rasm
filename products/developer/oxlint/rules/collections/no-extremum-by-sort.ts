import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = new Set(['sort', 'toSorted']);
const END = /^(?:0|-1)$/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noExtremumBySort = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a list sorted only to read one end of it', recommended: 'recommended' },
        messages: {
            sorted: 'The list is sorted to read one end of it, read that end in one pass with `Array.min` or `Array.max` and the same order',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isEndRead = (sorted: ESTree.Node): boolean => {
            const { parent } = sorted;
            const next = Pipes.next(sourceCode, sorted);
            const isIndexed = parent?.type === 'MemberExpression' && parent.computed && Nodes.isLiteral(parent.property, 0);
            const isAt = parent?.parent?.type === 'CallExpression' && Nodes.key(parent) === 'at' && END.test(sourceCode.getText(parent.parent.arguments[0]));
            const isTaken = Members.is(sourceCode, next?.callee, { Array: ['take', 'takeRight'] }) && Nodes.isLiteral(next?.rest[0], 1);
            return isIndexed || isAt || isTaken || Members.is(sourceCode, next?.callee, { Array: ['head', 'headNonEmpty', 'last', 'lastNonEmpty'] });
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['sort', 'sortBy', 'sortWith'] })
                    .flatMap((member) => Pipes.applied(sourceCode, member)?.node ?? [])
                    .filter(isEndRead)
                    .forEach((node) => context.report({ node, messageId: 'sorted' })),
            CallExpression: (node) => {
                if (node.callee.type === 'MemberExpression' && Members.of(sourceCode, node.callee) === undefined && NATIVE.has(Nodes.key(node.callee) ?? '') && isEndRead(node)) {
                    context.report({ node, messageId: 'sorted' });
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noExtremumBySort };
