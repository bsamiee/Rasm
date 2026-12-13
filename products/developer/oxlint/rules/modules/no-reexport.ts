import { defineRule } from '@oxlint/plugins';
import { Scopes } from '#/ast/scopes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReexport = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a second path to a name declared in another module', recommended: 'recommended' },
        messages: { reexport: 'Readers import from the module declaring the name, remove the second path to it' },
    },
    create: (context) => ({
        ExportAllDeclaration: (node) => context.report({ node, messageId: 'reexport' }),
        ExportNamedDeclaration: (node) => {
            if (node.source !== null || node.specifiers.some(({ local }) => Scopes.definition(Scopes.resolve(context.sourceCode, local))?.type === 'ImportBinding')) {
                context.report({ node, messageId: 'reexport' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReexport };
