import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = (sourceCode: SourceCode, node: ESTree.Node | undefined): boolean => {
    const member = Members.of(sourceCode, Scopes.origin(sourceCode, node));
    return member?.source === 'effect/sql' && member.module === 'SqlClient' && member.name === 'SqlClient';
};

const isSqlType = (sourceCode: SourceCode, annotation: ESTree.TSType | undefined): boolean => {
    const name = annotation?.type === 'TSTypeReference' ? annotation.typeName : undefined;
    const qualifier = name?.type === 'TSQualifiedName' ? name.left : undefined;
    const local = qualifier?.type === 'TSQualifiedName' ? qualifier.left : qualifier;
    const specifier = local === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, local))?.node;
    const imported = specifier?.type === 'ImportSpecifier' && qualifier?.type === 'Identifier' && specifier.imported.type === 'Identifier' ? specifier.imported.name : undefined;
    const namespace = specifier?.type === 'ImportNamespaceSpecifier' && qualifier?.type === 'TSQualifiedName' ? qualifier.right.name : undefined;
    const owner = specifier?.parent?.type === 'ImportDeclaration' && specifier.parent.source.value === 'effect/sql' ? (imported ?? namespace) : undefined;
    const type = name?.type === 'TSQualifiedName' ? name.right.name : undefined;
    return (owner === 'SqlClient' && (type === 'SqlClient' || type === 'Base')) || (owner === 'Statement' && type === 'Constructor');
};

const isSql = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const origin = Scopes.origin(sourceCode, node);
    const obtained =
        (origin?.type === 'YieldExpression' && origin.delegate && client(sourceCode, origin.argument ?? undefined)) ||
        (origin?.type === 'CallExpression' && Members.is(sourceCode, origin.callee, { Context: ['get'] }) && client(sourceCode, origin.arguments[1]));
    const candidates = origin === node || origin === undefined ? [node] : [node, origin];
    return (
        obtained ||
        candidates.some((candidate) => {
            const binding = candidate.type === 'Identifier' ? Scopes.resolve(sourceCode, candidate) : undefined;
            const definition = Scopes.definition(binding);
            const callback = definition?.type === 'Parameter' && Nodes.isCallable(definition.node) && definition.node.params[0] === definition.name ? definition.node : undefined;
            const use = callback?.parent?.type === 'CallExpression' && callback.parent.arguments[0] === callback ? callback.parent.callee : undefined;
            return (
                binding !== undefined &&
                !binding.references.some((reference) => !reference.init && reference.isWrite()) &&
                (isSqlType(sourceCode, definition?.name.typeAnnotation?.typeAnnotation) || (use?.type === 'MemberExpression' && Nodes.key(use) === 'use' && client(sourceCode, use.object)))
            );
        })
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noAssertedRowType = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report SQL row types asserted with a type argument',
    messages: { asserted: 'The row type is never checked against the query, decode rows with `SqlSchema.findAll`, `findOne`, `findOneOption`, or `findNonEmpty`' },
    check: {
        TSTypeParameterInstantiation: (node, { sourceCode }) => {
            const { parent, params: [row] } = node;
            const callee = parent.type === 'CallExpression' ? parent.callee : parent.type === 'TSInstantiationExpression' ? parent.expression : undefined;
            const receiver = callee?.type === 'MemberExpression' && Nodes.key(callee) === 'unsafe' ? callee.object : parent.type === 'TaggedTemplateExpression' ? parent.tag : undefined;
            const asserted = row !== undefined && row.type !== 'TSObjectKeyword' && (row.type !== 'TSTypeLiteral' || row.members.length > 0);
            return receiver !== undefined && asserted && isSql(sourceCode, receiver) ? [{ node, messageId: 'asserted' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noAssertedRowType };
