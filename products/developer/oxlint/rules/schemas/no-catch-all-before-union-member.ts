import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noCatchAllBeforeUnionMember = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a schema accepting every value listed before other union members', recommended: 'recommended' },
        messages: {
            shadowed: '`{{name}}` accepts every value, so later members never decode, list it last',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Schema: ['Union'] })
                    .flatMap(({ parent }) => {
                        const members = parent?.type === 'CallExpression' ? parent.arguments[0] : undefined;
                        return members?.type === 'ArrayExpression' ? members.elements.slice(0, -1) : [];
                    })
                    .filter((node) => node !== null)
                    .filter((node) => Members.is(sourceCode, node, { Schema: ['Any', 'Unknown', 'Void'] }))
                    .forEach((node) => context.report({ node, messageId: 'shadowed', data: { name: sourceCode.getText(node) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noCatchAllBeforeUnionMember };
