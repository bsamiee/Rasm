import { defineRule, type ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const root = (node: ESTree.Node): ESTree.Node => (node.type === 'MemberExpression' ? root(node.object) : node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noForwardedMember = defineRule({
    meta: {
        type: 'suggestion',
        fixable: 'code',
        messages: {
            imported: 'Readers import `{{value}}` from the module declaring it, remove member `{{key}}`',
            forwarded: 'Readers take `{{value}}` from its owner, remove member `{{key}}`',
            local: '`{{value}}` is read by member `{{key}}` alone, declare its value there',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Exports.members(sourceCode).forEach(({ key, node, value, nested }) => {
                    const variable = Scopes.resolve(sourceCode, root(value));
                    const definition = Scopes.definition(variable);
                    const data = { key, value: sourceCode.getText(value) };
                    if (variable === undefined || definition === undefined || !Scopes.isModuleLevel(variable)) {
                        return;
                    }
                    if (value.type === 'MemberExpression' && Nodes.key(value) === key && !nested) {
                        context.report({ node, messageId: 'forwarded', data });
                    }
                    if (value.type === 'Identifier' && definition.type === 'ImportBinding') {
                        context.report({ node, messageId: 'imported', data });
                    }
                    const { node: declarator } = definition;
                    if (value.type !== 'Identifier' || declarator.type !== 'VariableDeclarator' || declarator.id.type !== 'Identifier' || (declarator.id.typeAnnotation ?? null) !== null || declarator.init === null || Scopes.reads(variable).length > 1) {
                        return;
                    }
                    const { init, parent } = declarator;
                    const isMovable = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
                    context.report({
                        node,
                        messageId: 'local',
                        data,
                        fix: (fixer) => (isMovable ? [fixer.remove(parent), node.type === 'Property' && node.shorthand ? fixer.insertTextAfter(node, `: ${sourceCode.getText(init)}`) : fixer.replaceText(value, sourceCode.getText(init))] : null),
                    });
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noForwardedMember };
