import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import type { ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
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
            const variable = isRenamed ? Scopes.lookup(scope, local.name) : undefined;
            const reads = Scopes.reads(variable);
            const isOmitted = variable?.references.every((reference) => !reference.isRead()) === true && node.parent.properties.at(-1)?.type === 'RestElement';
            return isRenamed && !isOmitted && !Scopes.binds(scope, name) && !scope.through.some(({ identifier }) => identifier.name === name) && reads.every((reader) => !Scopes.binds(sourceCode.getScope(reader), name)) ? aliased(node, name, local.name) : [];
        },
        'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="Identifier"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.IdentifierReference }, { sourceCode }) => {
            const { id, init } = node;
            const variable = Scopes.resolve(sourceCode, init);
            const definition = Scopes.definition(variable);
            const isStable = definition !== undefined && (definition.type !== 'ImportBinding' || definition.node.type === 'ImportNamespaceSpecifier') && variable?.references.every((reference) => reference.init || !reference.isWrite()) === true;
            const isVisible = sourceCode
                .getDeclaredVariables(node)
                .flatMap(Scopes.reads)
                .every((reader) => Scopes.lookup(sourceCode.getScope(reader), init.name) === variable);
            return id.type === 'Identifier' && (id.typeAnnotation ?? null) === null && isStable && isVisible ? aliased(node, init.name, id.name) : [];
        },
        'VariableDeclaration[kind="const"] > VariableDeclarator[init.type="MemberExpression"]': (node: ESTree.VariableDeclarator & { readonly init: ESTree.MemberExpression }, { sourceCode }) => {
            const { id, init } = node;
            const owner = init.object.type === 'MemberExpression' ? init.object.object : init.object;
            const member = Members.of(sourceCode, init);
            const binding = owner.type === 'Identifier' ? Scopes.resolve(sourceCode, owner) : undefined;
            const reads = sourceCode.getDeclaredVariables(node)[0]?.references.filter((reference) => reference.isRead()) ?? [];
            return id.type === 'Identifier' &&
                (id.typeAnnotation ?? null) === null &&
                node.parent.parent?.type !== 'ExportNamedDeclaration' &&
                member?.module === 'Effect' &&
                (member.source === 'effect' || member.source === 'effect/Effect') &&
                binding !== undefined &&
                reads.length > 0 &&
                reads.every(({ identifier }) => Scopes.lookup(sourceCode.getScope(identifier), binding.name) === binding && identifier.parent.type !== 'ExportSpecifier' && (identifier.parent.type !== 'Property' || !identifier.parent.shorthand))
                ? aliased(node, sourceCode.getText(init), id.name)
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAliasedBinding };
