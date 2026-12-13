import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGuardedUnwrap = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
    messages: {
        unwrapped: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`',
        direct: 'Read the value or its fallback with `{{module}}.{{method}}({{subject}})`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.guards(sourceCode).flatMap(({ node, member, subject, field }) => {
                const test = node.parent.type === 'UnaryExpression' && node.parent.operator === '!' ? node.parent : node;
                const ternary = test.parent;
                const positive = (member.name !== 'isNone') === (test === node);
                const conditional = ternary.type === 'ConditionalExpression' && ternary.test === test ? ternary : undefined;
                const arm = conditional?.[positive ? 'consequent' : 'alternate'];
                const other = conditional?.[positive ? 'alternate' : 'consequent'];
                const payload =
                    arm === undefined || other === undefined || Nodes.isSuspended(sourceCode, arm) || Nodes.isSuspended(sourceCode, other)
                        ? undefined
                        : Scopes.resolve(sourceCode, subject)?.references.find(({ identifier }) => {
                              const { parent } = identifier;
                              return parent.type === 'MemberExpression' && parent.object === identifier && Nodes.key(parent) === field && Nodes.contains(arm, parent);
                          });
                const direct = payload !== undefined && payload.identifier.parent === arm && (member.module === 'Option' || (member.module === 'Result' && member.name === 'isSuccess'));
                const isUndefined = other !== undefined && Scopes.isGlobal(sourceCode, other, 'undefined');
                const choosesFallback = direct && (isUndefined || (other?.type === 'Literal' && other.value === null));
                const data = { guard: sourceCode.getText(node.callee), subject: sourceCode.getText(subject), field, module: member.module };
                return payload === undefined ? [] : [{ node: ternary, messageId: choosesFallback ? 'direct' : 'unwrapped', data: { ...data, method: isUndefined ? 'getOrUndefined' : 'getOrNull' } }];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGuardedUnwrap };
