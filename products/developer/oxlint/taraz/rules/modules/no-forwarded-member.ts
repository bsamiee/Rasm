import type { ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPublic = (node: ESTree.Node): boolean => !('accessibility' in node && (node.accessibility === 'private' || node.accessibility === 'protected')) && !('key' in node && node.key.type === 'PrivateIdentifier');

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
                const receiver = value.type === 'MemberExpression' ? value.object : value;
                const variable = Scopes.resolve(sourceCode, receiver);
                const definition = Scopes.definition(variable);
                const data = { key, value: sourceCode.getText(value) };
                const isOwned = variable !== undefined && definition !== undefined && Scopes.isModuleLevel(variable);
                const isImported = isOwned && definition.type === 'ImportBinding';
                const owner = definition?.node;
                const declared = owner?.type === 'VariableDeclarator' && owner.init !== null ? Nodes.unwrap(owner.init) : owner;
                const isExportedOwner = isOwned && !Nodes.contains(definition.node, node) && Exports.has(sourceCode, definition.node) && (!Nodes.isClass(declared) || !declared.body.body.some((member) => 'static' in member && member.static && Nodes.key(member) === key && !isPublic(member)));
                const [first, another] = Scopes.reads(variable);
                const declarator =
                    isOwned &&
                    value.type === 'Identifier' &&
                    definition.node.type === 'VariableDeclarator' &&
                    definition.node.parent.type === 'VariableDeclaration' &&
                    definition.node.parent.kind === 'const' &&
                    definition.node.id.type === 'Identifier' &&
                    (definition.node.id.typeAnnotation ?? null) === null &&
                    first === value &&
                    another === undefined &&
                    !Exports.has(sourceCode, definition.node)
                        ? definition.node
                        : undefined;
                const init = declarator?.init ?? undefined;
                const sharesScope = declarator !== undefined && sourceCode.getScope(value) === sourceCode.getScope(declarator);
                const isCallable = init !== undefined && Nodes.isCallable(Nodes.unwrap(init));
                const sameName = value.type === 'Identifier' && value.name === key;
                const next = declarator !== undefined && node.type === 'Property' && !node.computed && node.parent.type === 'ObjectExpression' ? Nodes.closest(node, Nodes.is('VariableDeclarator')) : undefined;
                const object = next?.init?.type === 'TSAsExpression' && next.init.typeAnnotation.type === 'TSTypeReference' && next.init.typeAnnotation.typeName.type === 'Identifier' && next.init.typeAnnotation.typeName.name === 'const' ? next.init.expression : next?.init;
                const declaration = declarator?.parent;
                const statement = next?.parent;
                const isFirstInitializer =
                    object?.type === 'ObjectExpression' &&
                    object.properties[0] === node &&
                    statement?.type === 'VariableDeclaration' &&
                    statement.declarations[0] === next &&
                    declaration?.type === 'VariableDeclaration' &&
                    declaration.declarations.at(-1) === declarator &&
                    sourceCode.getTokenAfter(declaration)?.range[0] === (statement.parent.type === 'ExportNamedDeclaration' ? statement.parent : statement).range[0];
                const canInline = declarator !== undefined && sharesScope && object === node.parent && (next?.id.typeAnnotation ?? null) === null && node.type === 'Property' && (!node.shorthand || key !== '__proto__') && (isCallable ? sameName : isFirstInitializer);
                const receiverName = Nodes.key(receiver);
                const members = node.type === 'MethodDefinition' && node.parent.type === 'ClassBody' && receiver.type === 'MemberExpression' && receiver.object.type === 'ThisExpression' && !receiver.optional && receiverName !== undefined ? node.parent.body : [];
                const isPublicReceiver =
                    node.type === 'MethodDefinition' &&
                    members
                        .flatMap<ESTree.Node>((member) => (member.type === 'MethodDefinition' && member.kind === 'constructor' ? member.value.params : [member]))
                        .some((member) => {
                            const parameter = member.type === 'TSParameterProperty' ? member.parameter : undefined;
                            const binding = parameter?.type === 'AssignmentPattern' ? parameter.left : parameter;
                            return isPublic(member) && (('static' in member && member.static === node.static && Nodes.key(member) === receiverName) || (!node.static && binding?.type === 'Identifier' && binding.name === receiverName));
                        });
                const isProjection = value.type === 'MemberExpression' && Nodes.key(value) === key && !nested && (isImported || isExportedOwner || isPublicReceiver);
                const messageId = (isProjection ? 'forwarded' : undefined) ?? (value.type === 'Identifier' && isImported ? 'imported' : undefined) ?? (canInline || (node.type === 'PropertyDefinition' && isCallable && sameName) ? 'local' : undefined);
                return messageId === undefined || !isPublic(node) ? [] : [{ node, messageId, data, suggest: canInline ? [{ messageId: 'inline', data, fix: Rule.inline(sourceCode, declarator, value) }] : [] }];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noForwardedMember };
