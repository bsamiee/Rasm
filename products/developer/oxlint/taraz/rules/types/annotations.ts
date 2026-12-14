import type { ESTree, Fixer } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertion = Nodes.is('TSAsExpression', 'TSTypeAssertion');
const chain = (node: ESTree.TSAsExpression | ESTree.TSTypeAssertion) => {
    const { expression, typeAnnotation, parent } = node;
    const literal = typeAnnotation.type === 'TSTypeReference' && typeAnnotation.typeName.type === 'Identifier' && typeAnnotation.typeName.name === 'const';
    return !literal && assertion(expression) && !assertion(parent) ? [{ node, messageId: 'chain' as const }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const annotations = Rule.family(import.meta.url, {
    'no-chained-assertion': {
        type: 'problem',
        description: 'Report a sequence of type assertions on a single value',
        messages: { chain: 'An intermediate assertion hides the original type. Check the value at its boundary or correct the receiving type' },
        check: { TSAsExpression: chain, TSTypeAssertion: chain },
    },
    'no-erased-literal': {
        type: 'problem',
        description: 'Preserve the inferred fields of a local literal',
        messages: { erased: { fix: 'Remove the broad annotation. Let the literal supply its keys and use satisfies to check a required contract' } },
        check: {
            VariableDeclarator: (node) => {
                const type = node.id.typeAnnotation?.typeAnnotation;
                return node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' && (type?.type === 'TSUnknownKeyword' || type?.type === 'TSObjectKeyword') && (node.init?.type === 'ObjectExpression' || node.init?.type === 'ArrayExpression')
                    ? [{ node: type, messageId: 'erased', to: (fixer: Fixer) => fixer.remove(type.parent) }]
                    : [];
            },
        },
    },
    'no-readonly-wrapper': {
        type: 'problem',
        description: 'Report `Readonly` around an inline property, array, or tuple type',
        messages: { wrapped: { fix: 'Write `readonly` on each member in place of `Readonly<{ … }>`' }, sequence: { fix: 'Write the array or tuple as `readonly` directly' } },
        check: {
            'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1]': (node, { sourceCode }) => {
                const literal = node.type === 'TSTypeReference' && Scopes.isGlobal(sourceCode, node.typeName, 'Readonly') ? node.typeArguments?.params[0] : undefined;
                const members = literal?.type === 'TSTypeLiteral' ? literal.members.filter(Nodes.is('TSPropertySignature', 'TSIndexSignature')) : undefined;
                const marked = literal?.type === 'TSTypeOperator' && literal.operator === 'readonly';
                const sequence = literal?.type === 'TSArrayType' || literal?.type === 'TSTupleType' || marked;
                const wrap = sequence && (node.parent?.type === 'TSArrayType' || (node.parent?.type === 'TSIndexedAccessType' && node.parent.objectType === node));
                const prefix = (wrap ? '(' : '') + (sequence && !marked ? 'readonly ' : '');
                return literal !== undefined && (sequence || (literal.type === 'TSTypeLiteral' && members?.length === literal.members.length))
                    ? [
                          {
                              node,
                              messageId: sequence ? 'sequence' : 'wrapped',
                              to: (fixer: Fixer) =>
                                  sourceCode.getCommentsInside(node).every((comment) => Nodes.contains(literal, comment))
                                      ? [fixer.replaceTextRange([node.range[0], literal.range[0]], prefix), ...(members ?? []).filter(({ readonly }) => !readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')), fixer.replaceTextRange([literal.range[1], node.range[1]], wrap ? ')' : '')]
                                      : null,
                          },
                      ]
                    : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { annotations };
