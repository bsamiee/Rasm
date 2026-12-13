import { defineRule, type ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';

// --- [OPERATIONS] ----------------------------------------------------------------------

const root = (node: ESTree.Node | null): ESTree.Node | null => (node?.type === 'CallExpression' ? root(node.callee) : node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a module exporting more than one name', recommended: 'recommended' },
        messages: { second: 'The module already exports `{{first}}`, make `{{name}}` a member of it, or keep it private' },
    },
    create: (context) => ({
        Program: () => {
            const exported = new Map(Exports.list(context.sourceCode).map((item) => [item.name, item])).values().toArray();
            const isSchemaGroup = exported.every(({ declared }) => declared?.type === 'ClassDeclaration' && Members.is(context.sourceCode, root(declared.superClass), { Schema: ['Class', 'Opaque', 'TaggedClass'] }));
            if (!isSchemaGroup) {
                exported.slice(1).forEach(({ name, node }) => context.report({ node, messageId: 'second', data: { name, first: exported[0]?.name ?? name } }));
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
