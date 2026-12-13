import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import type { ESTree, SourceCode, Variable } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VALUE = /^[a-z][a-zA-Z\d]*$/u;
const PRIMITIVES: ReadonlySet<ESTree.TSType['type']> = new Set(['TSBigIntKeyword', 'TSBooleanKeyword', 'TSNeverKeyword', 'TSNullKeyword', 'TSNumberKeyword', 'TSObjectKeyword', 'TSStringKeyword', 'TSSymbolKeyword', 'TSUndefinedKeyword', 'TSUnknownKeyword', 'TSVoidKeyword']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBindable = (name: string): boolean => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);

const aliased = (node: ESTree.Node, name: string, alias: string) => [{ node, messageId: 'aliased' as const, data: { name, alias } }];

const canRename = (variable: Variable | undefined, name: string): boolean => variable !== undefined && !Scopes.binds(variable.scope, name) && !variable.scope.through.some(({ identifier }) => identifier.name === name) && variable.references.every(({ from }) => !Scopes.binds(from, name));

const rootName = (name: ESTree.TSTypeName): ESTree.IdentifierReference | undefined => {
    const root = name.type === 'TSQualifiedName' ? rootName(name.left) : name;
    return root?.type === 'Identifier' ? root : undefined;
};

const canRead = (sourceCode: SourceCode, root: ESTree.IdentifierReference, variable: Variable | undefined): boolean => {
    const owner = Scopes.resolve(sourceCode, root);
    return variable?.defs.length === 1 && variable !== owner && variable.references.every(({ from, init }) => init || Scopes.lookup(from, root.name) === owner);
};

const unparenthesized = (type: ESTree.TSType): ESTree.TSType => (type.type === 'TSParenthesizedType' ? unparenthesized(type.typeAnnotation) : type);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAliasedBinding = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a second name bound to an import, export, destructured key, type, or constant',
    messages: {
        aliased: '`{{alias}}` is a second name for `{{name}}`, use `{{name}}` itself',
        collision: 'Rename the local declaration of `{{name}}` and import `{{name}}` without `{{alias}}`',
    },
    check: {
        ImportSpecifier: (node, { sourceCode }) => {
            const name = Exports.name(node.imported);
            const variable = name !== node.local.name && isBindable(name) ? Scopes.declared(sourceCode, node.local) : undefined;
            const colliding = Scopes.definition(variable?.scope.set.get(name));
            const declared = colliding?.parent?.type === 'VariableDeclaration' ? colliding.parent : colliding?.node;
            const local = colliding !== undefined && colliding.type !== 'ImportBinding' && declared !== undefined && (!('declare' in declared) || !declared.declare) && declared.parent?.type !== 'ExportNamedDeclaration' && !Exports.has(sourceCode, colliding.node);
            const messageId = local ? 'collision' : 'aliased';
            return local || canRename(variable, name) ? [{ node, messageId, data: { name, alias: node.local.name } }] : [];
        },
        TSImportEqualsDeclaration: (node, { sourceCode }) => {
            const { id, moduleReference } = node;
            const target = moduleReference.type === 'TSExternalModuleReference' ? undefined : rootName(moduleReference);
            return target !== undefined && canRead(sourceCode, target, Scopes.declared(sourceCode, id)) ? aliased(node, sourceCode.getText(moduleReference), id.name) : [];
        },
        TSTypeAliasDeclaration: (node, { sourceCode }) => {
            const { id, typeAnnotation, typeParameters } = node;
            const type = unparenthesized(typeAnnotation);
            const target = type.type === 'TSTypeReference' ? rootName(type.typeName) : undefined;
            const direct = PRIMITIVES.has(type.type) || (type.type === 'TSImportType' && type.qualifier !== null);
            const parameters = typeParameters?.params;
            const args = type.type === 'TSTypeReference' || type.type === 'TSImportType' ? type.typeArguments?.params : undefined;
            const transparent =
                (target !== undefined || direct) &&
                (parameters?.length ?? 0) === (args?.length ?? 0) &&
                (parameters?.every((parameter, index) => {
                    const input = args?.[index];
                    const argument = input === undefined ? undefined : unparenthesized(input);
                    return (
                        parameter.name.name !== target?.name &&
                        parameter.constraint === null &&
                        parameter.default === null &&
                        !parameter.const &&
                        !parameter.in &&
                        !parameter.out &&
                        argument?.type === 'TSTypeReference' &&
                        argument.typeArguments === null &&
                        argument.typeName.type === 'Identifier' &&
                        argument.typeName.name === parameter.name.name
                    );
                }) ??
                    true);
            const variable = transparent ? Scopes.lookup(sourceCode.getScope(node), id.name) : undefined;
            const secondName = variable !== undefined && (target === undefined ? variable.defs.length === 1 : canRead(sourceCode, target, variable));
            return secondName ? aliased(node, sourceCode.getText(type), id.name) : [];
        },
        ExportSpecifier: (node, { sourceCode }) => {
            const name = Exports.name(node.local);
            const alias = Exports.name(node.exported);
            const reexport = node.parent.type === 'ExportNamedDeclaration' && (node.parent.source !== null || Scopes.definition(Scopes.resolve(sourceCode, node.local))?.type === 'ImportBinding');
            return name !== alias && isBindable(alias) && !reexport ? aliased(node, name, alias) : [];
        },
        'ObjectPattern > Property[shorthand=false]': (node: ESTree.BindingProperty & { readonly parent: ESTree.ObjectPattern }, { sourceCode }) => {
            const name = Nodes.key(node) ?? '';
            const local = node.value.type === 'AssignmentPattern' ? node.value.left : node.value;
            const isRenamed = local.type === 'Identifier' && local.name !== name && isBindable(name) && (!VALUE.test(local.name) || VALUE.test(name));
            const variable = isRenamed ? Scopes.declared(sourceCode, local) : undefined;
            const isOmitted = variable?.references.every((reference) => !reference.isRead()) === true && node.parent.properties.at(-1)?.type === 'RestElement';
            return isRenamed && !isOmitted && canRename(variable, name) ? aliased(node, name, local.name) : [];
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
                member !== undefined &&
                (member.source === 'effect' || member.source.startsWith('effect/')) &&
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
