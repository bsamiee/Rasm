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
        messages: {
            late: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: ['uninterruptible'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const next = step === undefined ? undefined : Pipes.next(sourceCode, step.node);
                    const isDecided = next?.rest.some((argument) => argument.type === 'ObjectExpression' && (Nodes.property(argument, 'uninterruptible') !== undefined || argument.properties.some(({ type }) => type === 'SpreadElement'))) === true;
                    if (next !== undefined && !isDecided && Members.is(sourceCode, next.callee, { Effect: STARTERS })) {
                        context.report({ node: next.node, messageId: 'late', data: { name: sourceCode.getText(next.callee) } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPipedUninterruptibleFork };
