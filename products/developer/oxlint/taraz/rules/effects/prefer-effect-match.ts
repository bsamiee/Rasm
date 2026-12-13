import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferEffectMatch = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Collect repeated decisions on one discriminant in a match or lookup table',
    messages: { dispatch: 'Select by key for constant results, or use Match with one arm per case' },
    check: {
        ConditionalExpression: (node, { sourceCode }) => {
            const subject = node.alternate.type === 'ConditionalExpression' ? Nodes.compared(node.test) : undefined;
            const next = node.alternate.type === 'ConditionalExpression' ? Nodes.compared(node.alternate.test) : undefined;
            const prior = node.parent.type === 'ConditionalExpression' && node.parent.alternate === node ? Nodes.compared(node.parent.test) : undefined;
            return subject !== undefined &&
                next !== undefined &&
                (subject.type === 'Identifier' || (subject.type === 'MemberExpression' && subject.object.type === 'Identifier' && Nodes.key(subject) !== undefined)) &&
                Nodes.equal(sourceCode, subject, next) &&
                (prior === undefined || !Nodes.equal(sourceCode, subject, prior))
                ? [{ node, messageId: 'dispatch' }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferEffectMatch };
