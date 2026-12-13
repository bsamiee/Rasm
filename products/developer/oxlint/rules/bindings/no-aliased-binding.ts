import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import { defineRule, type ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VALUE = /^[a-z][a-zA-Z\d]*$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBindable = (name: string): boolean => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAliasedBinding = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a second name bound to an import, export, destructured key, type, or constant', recommended: 'recommended' },
        messages: { aliased: '`{{alias}}` is a second name for `{{name}}`, use `{{name}}` itself' },
    },
    create: (context) => ({
        ImportSpecifier: (node) => {
            const name = Exports.name(node.imported);
            const alias = node.local.name;
            if (name !== alias && isBindable(name) && !Scopes.binds(context.sourceCode.getScope(node), name)) {
                context.report({ node, messageId: 'aliased', data: { name, alias } });
            }
        },
        'TSTypeAliasDeclaration[typeAnnotation.type="TSTypeReference"]': (node: ESTree.TSTypeAliasDeclaration & { readonly typeAnnotation: ESTree.TSTypeReference }) => {
            const { id, typeAnnotation, typeParameters } = node;
            if ((typeParameters ?? null) === null && (typeAnnotation.typeArguments ?? null) === null && context.sourceCode.getScope(node).set.get(id.name)?.defs.length === 1) {
                context.report({ node, messageId: 'aliased', data: { name: context.sourceCode.getText(typeAnnotation), alias: id.name } });
            }
        },
        ExportSpecifier: (node) => {
            const name = Exports.name(node.local);
            const alias = Exports.name(node.exported);
            if (name !== alias && isBindable(alias)) {
                context.report({ node, messageId: 'aliased', data: { name, alias } });
            }
        },
        'ObjectPattern > Property[computed=false][shorthand=false]': (node: ESTree.BindingProperty & { readonly parent: ESTree.ObjectPattern }) => {
            const name = Nodes.key(node) ?? '';
            const local = node.value.type === 'AssignmentPattern' ? node.value.left : node.value;
            const scope = context.sourceCode.getScope(node);
            const isRenamed = local.type === 'Identifier' && local.name !== name && isBindable(name) && (!VALUE.test(local.name) || VALUE.test(name));
            const isOmitted = isRenamed && node.parent.properties.at(-1)?.type === 'RestElement' && scope.set.get(local.name)?.references.every((reference) => !reference.isRead()) === true;
            if (isRenamed && !isOmitted && !Scopes.binds(scope, name) && !scope.through.some(({ identifier }) => identifier.name === name)) {
                context.report({ node, messageId: 'aliased', data: { name, alias: local.name } });
            }
        },
        'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="Identifier"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.IdentifierReference }) => {
            const { id, init } = node;
            const variable = Scopes.resolve(context.sourceCode, init);
            const isConstant = variable?.references.every((reference) => reference.init || !reference.isWrite()) ?? init.name !== 'undefined';
            const isNarrowedImport = variable?.defs[0]?.type === 'ImportBinding' && Nodes.closest(node, (ancestor): ancestor is ESTree.IfStatement => ancestor.type === 'IfStatement' && Scopes.reads(variable).some((read) => Nodes.contains(ancestor.test, read))) !== undefined;
            if (id.type === 'Identifier' && (id.typeAnnotation ?? null) === null && isConstant && !isNarrowedImport) {
                context.report({ node, messageId: 'aliased', data: { name: init.name, alias: id.name } });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAliasedBinding };
