import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = new Set(['sort', 'toSorted']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noExtremumBySort = defineRule({
    meta: {
        type: 'problem',
        messages: {
            sorted: 'The list is sorted to read one end of it, read that end in one pass with `Array.min` or `Array.max` and the same order',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const report = (sorted: ESTree.Node) => {
            const { parent } = sorted;
            const next = Pipes.next(sourceCode, sorted);
            const isIndexed = parent?.type === 'MemberExpression' && parent.computed && Nodes.isLiteral(parent.property, 0);
            const isAt = parent?.parent?.type === 'CallExpression' && Nodes.key(parent) === 'at' && /^(?:0|-1)$/u.test(sourceCode.getText(parent.parent.arguments[0]));
            const isTaken = Members.is(sourceCode, next?.callee, { Array: ['take', 'takeRight'] }) && Nodes.isLiteral(next?.rest[0], 1);
            if (isIndexed || isAt || isTaken || Members.is(sourceCode, next?.callee, { Array: ['head', 'headNonEmpty', 'last', 'lastNonEmpty'] })) {
                context.report({ node: sorted, messageId: 'sorted' });
            }
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['sort', 'sortBy', 'sortWith'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    if (step !== undefined) {
                        report(step.node);
                    }
                }),
            CallExpression: (node) => {
                if (node.callee.type === 'MemberExpression' && Members.of(sourceCode, node.callee) === undefined && NATIVE.has(Nodes.key(node.callee) ?? '')) {
                    report(node);
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noExtremumBySort };
