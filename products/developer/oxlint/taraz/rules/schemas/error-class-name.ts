import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ERRORS = { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const errorClassName = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Require the `Error` suffix on error classes',
    messages: { suffix: 'Error class `{{name}}` takes the suffix `Error`' },
    check: {
        ClassBody: ({ parent: owner }, { sourceCode }) => {
            const id = Nodes.isClass(owner) ? owner.id : null;
            const base = Nodes.isClass(owner) && id !== null && !id.name.endsWith('Error') ? Nodes.head(Scopes.origin(sourceCode, Nodes.head(owner.superClass))) : undefined;
            const callee = base?.type === 'TSInstantiationExpression' ? base.expression : base;
            return id !== null && Members.is(sourceCode, callee, ERRORS) ? [{ node: id, messageId: 'suffix', data: { name: id.name } }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errorClassName };
