import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STARTERS = ['forkChild', 'forkDetach', 'forkIn', 'forkScoped', 'runCallback', 'runFork', 'runPromise', 'runPromiseExit'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPipedUninterruptibleFork = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a fork made uninterruptible after it starts', recommended: 'recommended' },
        messages: {
            late: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: ['uninterruptible'] })
                    .flatMap((member) => Pipes.applied(sourceCode, member) ?? [])
                    .flatMap(({ node }) => Pipes.next(sourceCode, node) ?? [])
                    .filter(({ callee, rest }) => Members.is(sourceCode, callee, { Effect: STARTERS }) && !rest.some((argument) => argument.type === 'ObjectExpression' && (Nodes.property(argument, 'uninterruptible') !== undefined || argument.properties.some(({ type }) => type === 'SpreadElement'))))
                    .forEach(({ node, callee }) => context.report({ node, messageId: 'late', data: { name: sourceCode.getText(callee) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPipedUninterruptibleFork };
