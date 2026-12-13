import { defineRule, type ESTree } from '@oxlint/plugins';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReadonlyWrapper = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report `Readonly<{ … }>` in place of `readonly` members', recommended: 'recommended' },
        fixable: 'code',
        messages: {
            wrapped: 'Write `readonly` on each member in place of `Readonly<{ … }>`',
        },
    },
    create: (context) => ({
        'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1][typeArguments.params.0.type="TSTypeLiteral"]': (node: ESTree.TSTypeReference & { readonly typeArguments: { readonly params: readonly [ESTree.TSTypeLiteral] } }) => {
            const [literal] = node.typeArguments.params;
            const open = literal.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly);
            context.report({
                node,
                messageId: 'wrapped',
                fix: (fixer) => [fixer.removeRange([node.range[0], literal.range[0]]), ...open.map((member) => fixer.insertTextBefore(member, 'readonly ')), fixer.removeRange([literal.range[1], node.range[1]])],
            });
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReadonlyWrapper };
