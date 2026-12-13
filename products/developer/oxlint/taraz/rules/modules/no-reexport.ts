import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReexport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a second path to a name declared in another module',
    messages: { reexport: 'Readers import from the module declaring the name, remove the second path to it' },
    check: {
        ExportAllDeclaration: (node) => [{ node, messageId: 'reexport' }],
        ExportDefaultDeclaration: (node, { sourceCode }) => (Scopes.definition(Scopes.resolve(sourceCode, node.declaration))?.type === 'ImportBinding' ? [{ node, messageId: 'reexport' }] : []),
        ExportNamedDeclaration: (node, { sourceCode }) => (node.source !== null || node.specifiers.some(({ local }) => Scopes.definition(Scopes.resolve(sourceCode, local))?.type === 'ImportBinding') ? [{ node, messageId: 'reexport' }] : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReexport };
