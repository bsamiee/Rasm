import { defineRule, type ESTree } from '@oxlint/plugins';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReadonlyWrapper = defineRule({
    meta: {
        type: 'problem',
        fixable: 'code',
        messages: {
            wrapped: 'Write `readonly` on each member in place of `Readonly<{ … }>`',
        },
    },
    create: (context) => ({
        'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1]': (node: ESTree.TSTypeReference) => {
            const literal = node.typeArguments?.params[0];
            if (literal?.type === 'TSTypeLiteral') {
                context.report({
                    node,
                    messageId: 'wrapped',
                    fix: (fixer) => [
                        fixer.removeRange([node.range[0], literal.range[0]]),
                        ...literal.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                        fixer.removeRange([literal.range[1], node.range[1]]),
                    ],
                });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReadonlyWrapper };
