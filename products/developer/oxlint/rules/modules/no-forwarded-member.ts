import { defineRule, type ESTree, type Fixer } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const root = (node: ESTree.Node): ESTree.Node => (node.type === 'MemberExpression' ? root(node.object) : node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noForwardedMember = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report an exported member that forwards a value its owner or importer already holds', recommended: 'recommended' },
        hasSuggestions: true,
        messages: {
            imported: 'Readers import `{{value}}` from the module declaring it, remove member `{{key}}`',
            forwarded: 'Readers take `{{value}}` from its owner, remove member `{{key}}`',
            local: '`{{value}}` is read by member `{{key}}` alone, declare its value there',
            inline: 'Move the value of `{{value}}` into member `{{key}}`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Exports.members(sourceCode)
                    .flatMap(({ key, node, value, nested }) => {
                        const variable = Scopes.resolve(sourceCode, root(value));
                        const definition = Scopes.definition(variable);
                        const data = { key, value: sourceCode.getText(value) };
                        const isOwned = variable !== undefined && definition !== undefined && Scopes.isModuleLevel(variable);
                        const declarator =
                            isOwned && value.type === 'Identifier' && definition.node.type === 'VariableDeclarator' && definition.node.id.type === 'Identifier' && (definition.node.id.typeAnnotation ?? null) === null && definition.node.init !== null && Scopes.reads(variable).length <= 1
                                ? definition.node
                                : undefined;
                        const moved = declarator?.parent.type === 'VariableDeclaration' && declarator.parent.declarations.length === 1 ? declarator.parent : undefined;
                        const lifted = sourceCode.getText(declarator?.init);
                        return [
                            ...(isOwned && value.type === 'MemberExpression' && Nodes.key(value) === key && !nested ? [{ node, messageId: 'forwarded', data }] : []),
                            ...(isOwned && value.type === 'Identifier' && definition.type === 'ImportBinding' ? [{ node, messageId: 'imported', data }] : []),
                            ...(declarator === undefined
                                ? []
                                : [{ node, messageId: 'local', data, suggest: moved === undefined ? [] : [{ messageId: 'inline', data, fix: (fixer: Fixer) => [fixer.remove(moved), node.type === 'Property' && node.shorthand ? fixer.insertTextAfter(node, `: ${lifted}`) : fixer.replaceText(value, lifted)] }] }]),
                        ];
                    })
                    .forEach((finding) => context.report(finding)),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noForwardedMember };
