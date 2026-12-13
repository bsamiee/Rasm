import type { ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const root = (node: ESTree.Node): ESTree.Node => (node.type === 'MemberExpression' ? root(node.object) : node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noForwardedMember = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an exported member or accessor that forwards a value its owner or importer already holds',
    hasSuggestions: true,
    messages: {
        imported: 'Readers import `{{value}}` from the module declaring it, remove member `{{key}}`',
        forwarded: 'Readers take `{{value}}` from its owner, remove member `{{key}}`',
        local: '`{{value}}` is read by member `{{key}}` alone, declare its value there',
        inline: 'Move the value of `{{value}}` into member `{{key}}`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Exports.members(sourceCode).flatMap(({ key, node, value, nested }) => {
                const base = root(value);
                const variable = Scopes.resolve(sourceCode, base);
                const definition = Scopes.definition(variable);
                const data = { key, value: sourceCode.getText(value) };
                const isOwned = variable !== undefined && definition !== undefined && Scopes.isModuleLevel(variable);
                const isAccessor = node.type === 'MethodDefinition' && base.type === 'ThisExpression' && value.type === 'MemberExpression' && value.object !== base;
                const declarator =
                    isOwned &&
                    value.type === 'Identifier' &&
                    definition.node.type === 'VariableDeclarator' &&
                    definition.node.id.type === 'Identifier' &&
                    (definition.node.id.typeAnnotation ?? null) === null &&
                    definition.node.init !== null &&
                    Scopes.reads(variable).length <= 1 &&
                    !Exports.has(sourceCode, definition.node)
                        ? definition.node
                        : undefined;
                return [
                    (isOwned || isAccessor) && value.type === 'MemberExpression' && Nodes.key(value) === key && !nested ? [{ node, messageId: 'forwarded', data }] : [],
                    isOwned && value.type === 'Identifier' && definition.type === 'ImportBinding' ? [{ node, messageId: 'imported', data }] : [],
                    declarator === undefined ? [] : [{ node, messageId: 'local', data, suggest: [{ messageId: 'inline', data, fix: Rule.inline(sourceCode, declarator, value) }] }],
                ];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noForwardedMember };
