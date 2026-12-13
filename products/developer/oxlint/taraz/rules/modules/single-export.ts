import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEMA_CLASSES = { Schema: ['Class', 'Opaque', 'TaggedClass'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a module exporting more than one name',
    messages: { second: 'The module already exports `{{first}}`, make `{{name}}` a member of it, or keep it private' },
    check: {
        Program: (_, { sourceCode }) => {
            const exported = new Map(Exports.list(sourceCode).map((item) => [item.name, item])).values().toArray();
            const isSchemaGroup = exported.every(({ declared }) => declared?.type === 'ClassDeclaration' && Members.is(sourceCode, Nodes.head(declared.superClass), SCHEMA_CLASSES));
            return isSchemaGroup ? [] : exported.slice(1).map(({ name, node }) => ({ node, messageId: 'second', data: { name, first: exported[0]?.name ?? name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
