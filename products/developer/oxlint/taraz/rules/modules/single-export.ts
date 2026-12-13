import { Exports } from '#/ast/exports';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report distinct runtime names for a single module',
    messages: { second: '`{{name}}` adds a second export beside `{{first}}`. Keep the implementation private and let the owner provide its behavior' },
    check: {
        Program: (_, { sourceCode }) => {
            const [first, ...rest] = Exports.list(sourceCode).filter(({ node }) => node.type !== 'ExportSpecifier' || (node.parent.type === 'ExportNamedDeclaration' && node.parent.source === null));
            return rest.filter(({ name }) => name !== first?.name).map(({ name, node }) => ({ node, messageId: 'second', data: { name, first: first?.name ?? name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
