import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STARTERS = ['forkChild', 'forkDetach', 'forkIn', 'forkScoped', 'runCallback', 'runFork', 'runPromise', 'runPromiseExit'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPipedUninterruptibleFork = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a fork made uninterruptible after it starts',
    messages: {
        late: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['uninterruptible'] })
                .flatMap((member) => Pipes.applied(sourceCode, member) ?? [])
                .flatMap(({ node }) => Pipes.next(sourceCode, node) ?? [])
                .flatMap(({ node, callee, rest }) =>
                    Members.is(sourceCode, callee, { Effect: STARTERS }) && !rest.some((argument) => argument.type === 'ObjectExpression' && (Nodes.property(argument, 'uninterruptible') !== undefined || argument.properties.some(Nodes.is('SpreadElement'))))
                        ? [{ node, messageId: 'late', data: { name: sourceCode.getText(callee) } }]
                        : [],
                ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPipedUninterruptibleFork };
