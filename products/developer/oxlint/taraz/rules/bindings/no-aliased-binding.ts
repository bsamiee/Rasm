import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import type { ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VALUE = /^[a-z][a-zA-Z\d]*$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBindable = (name: string): boolean => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);

const aliased = (node: ESTree.Node, name: string, alias: string) => [{ node, messageId: 'aliased' as const, data: { name, alias } }];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAliasedBinding = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a second name bound to an import, export, destructured key, type, or constant',
    messages: { aliased: '`{{alias}}` is a second name for `{{name}}`, use `{{name}}` itself' },
    check: {
        ImportSpecifier: (node, { sourceCode }) => {
            const name = Exports.name(node.imported);
            return name !== node.local.name && isBindable(name) && !Scopes.binds(sourceCode.getScope(node), name) ? aliased(node, name, node.local.name) : [];
        },
        'TSTypeAliasDeclaration[typeAnnotation.type="TSTypeReference"]': (node: ESTree.TSTypeAliasDeclaration & { readonly typeAnnotation: ESTree.TSTypeReference }, { sourceCode }) => {
            const { id, typeAnnotation, typeParameters } = node;
            return (typeParameters ?? null) === null && (typeAnnotation.typeArguments ?? null) === null && sourceCode.getScope(node).set.get(id.name)?.defs.length === 1 ? aliased(node, sourceCode.getText(typeAnnotation), id.name) : [];
        },
        ExportSpecifier: (node) => {
            const name = Exports.name(node.local);
            const alias = Exports.name(node.exported);
            return name !== alias && isBindable(alias) ? aliased(node, name, alias) : [];
        },
        'ObjectPattern > Property[computed=false][shorthand=false]': (node: ESTree.BindingProperty & { readonly parent: ESTree.ObjectPattern }, { sourceCode }) => {
            const name = Nodes.key(node) ?? '';
            const local = node.value.type === 'AssignmentPattern' ? node.value.left : node.value;
            const scope = sourceCode.getScope(node);
            const isRenamed = local.type === 'Identifier' && local.name !== name && isBindable(name) && (!VALUE.test(local.name) || VALUE.test(name));
            const isOmitted = isRenamed && node.parent.properties.at(-1)?.type === 'RestElement' && scope.set.get(local.name)?.references.every((reference) => !reference.isRead()) === true;
            return isRenamed && !isOmitted && !Scopes.binds(scope, name) && !scope.through.some(({ identifier }) => identifier.name === name) ? aliased(node, name, local.name) : [];
        },
        'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="Identifier"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.IdentifierReference }, { sourceCode }) => {
            const { id, init } = node;
            const variable = Scopes.resolve(sourceCode, init);
            const isConstant = variable?.references.every((reference) => reference.init || !reference.isWrite()) ?? init.name !== 'undefined';
            const isNarrowedImport = variable?.defs[0]?.type === 'ImportBinding' && Nodes.closest(node, (ancestor): ancestor is ESTree.IfStatement => ancestor.type === 'IfStatement' && Scopes.reads(variable).some((read) => Nodes.contains(ancestor.test, read))) !== undefined;
            return id.type === 'Identifier' && (id.typeAnnotation ?? null) === null && isConstant && !isNarrowedImport ? aliased(node, init.name, id.name) : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAliasedBinding };
