import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGuardedUnwrap = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
    messages: { unwrapped: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.guards(sourceCode).flatMap(({ node, member, subject, field }) => {
                const test = node.parent.type === 'UnaryExpression' && node.parent.operator === '!' ? node.parent : node;
                const ternary = test.parent;
                const positive = (member.name !== 'isNone') === (test === node);
                const branch = positive ? 'consequent' : 'alternate';
                const arm = ternary.type === 'ConditionalExpression' && ternary.test === test ? ternary[branch] : undefined;
                const isUnwrapped =
                    arm !== undefined &&
                    Scopes.resolve(sourceCode, subject)?.references.some(({ identifier }) => {
                        const read = identifier.parent;
                        return read.type === 'MemberExpression' && read.object === identifier && Nodes.key(read) === field && Nodes.contains(arm, read);
                    }) === true;
                return isUnwrapped ? [{ node: ternary, messageId: 'unwrapped', data: { guard: sourceCode.getText(node.callee), subject: sourceCode.getText(subject), field, module: member.module } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGuardedUnwrap };
