import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noErrorAliasInFailure = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report native errors hidden behind a local binding in an Effect failure',
    messages: { error: 'Use a tagged domain error for a recoverable failure or retain the underlying error as the cause of an existing error type' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['fail'] }).flatMap((member) => {
                const value = Nodes.call(member)?.arguments[0];
                const creation = Scopes.origin(sourceCode, value);
                const callee = creation?.type === 'NewExpression' || creation?.type === 'CallExpression' ? creation.callee : undefined;
                const constructor = Scopes.origin(sourceCode, callee);
                return value !== undefined && constructor !== undefined && (creation !== value || constructor !== callee) && Scopes.isGlobal(sourceCode, constructor, 'Error') && Members.isCore(sourceCode, member, { Effect: ['fail'] }) ? [{ node: value, messageId: 'error' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noErrorAliasInFailure };
