import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noCatchAllBeforeUnionMember = defineRule({
    meta: {
        type: 'problem',
        messages: {
            shadowed: '`{{name}}` accepts every value, so later members never decode, list it last',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Schema: ['Union'] }).forEach(({ parent }) => {
                    const members = parent?.type === 'CallExpression' ? parent.arguments[0] : undefined;
                    const earlier = members?.type === 'ArrayExpression' ? members.elements.slice(0, -1) : [];
                    earlier.forEach((node) => {
                        if (node !== null && Members.is(sourceCode, node, { Schema: ['Any', 'Unknown', 'Void'] })) {
                            context.report({ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } });
                        }
                    });
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noCatchAllBeforeUnionMember };
