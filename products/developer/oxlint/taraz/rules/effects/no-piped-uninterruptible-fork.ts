import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFERRED = new Set(['forkChild', 'forkDetach', 'forkIn', 'forkScoped']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPipedUninterruptibleFork = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a fork made uninterruptible after it starts',
    messages: {
        late: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['uninterruptible'] }).flatMap((member) => {
                const applied = Pipes.applied(sourceCode, member);
                const fork = applied === undefined ? undefined : Pipes.next(sourceCode, applied.node);
                const callee = Scopes.origin(sourceCode, fork?.callee);
                const operation = Members.of(sourceCode, Nodes.head(callee));
                const options = (callee?.type === 'CallExpression' ? callee.arguments : fork?.rest)?.[operation?.name === 'forkIn' ? 1 : 0];
                const start = Scopes.property(sourceCode, options, 'startImmediately');
                const deferred = start === null || (start !== undefined && (Nodes.isLiteral(start, false) || Scopes.isGlobal(sourceCode, start, 'undefined')));
                const stated = Scopes.value(sourceCode, options);
                const defaults = options === undefined || (stated !== undefined && stated.value === undefined);
                return applied?.subject !== undefined && fork !== undefined && callee !== undefined && operation?.module === 'Effect' && DEFERRED.has(operation.name) && (defaults || (deferred && Scopes.property(sourceCode, options, 'uninterruptible') === null))
                    ? [{ node: fork.node, messageId: 'late', data: { name: sourceCode.getText(Nodes.head(callee) ?? callee) } }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPipedUninterruptibleFork };
