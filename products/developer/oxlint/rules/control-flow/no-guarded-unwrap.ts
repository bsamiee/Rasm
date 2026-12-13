import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGuardedUnwrap = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
    messages: { unwrapped: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.guards(sourceCode).flatMap(({ node, member, subject, field }) => {
                const test = node.parent?.type === 'UnaryExpression' && node.parent.operator === '!' ? node.parent : node;
                const ternary = test.parent?.type === 'ConditionalExpression' && test.parent.test === test ? test.parent : undefined;
                const isUnwrapped =
                    ternary !== undefined &&
                    [ternary.consequent, ternary.alternate].some((arm) => Nodes.has(sourceCode, arm, { matches: (held) => held.type === 'MemberExpression' && Nodes.key(held) === field && Nodes.equal(sourceCode, held.object, subject) }));
                return isUnwrapped ? [{ node: ternary, messageId: 'unwrapped', data: { guard: sourceCode.getText(node.callee), subject: sourceCode.getText(subject), field, module: member.module } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGuardedUnwrap };
