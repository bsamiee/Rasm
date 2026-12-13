import type { Fixer } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReadonlyWrapper = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report `Readonly` around an inline property, array, or tuple type',
    fixable: 'code',
    messages: { wrapped: 'Write `readonly` on each member in place of `Readonly<{ … }>`', sequence: 'Write the array or tuple as `readonly` directly' },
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
                          ...(sourceCode.getCommentsInside(node).every((comment) => comment.range[0] >= literal.range[0] && comment.range[1] <= literal.range[1])
                              ? {
                                    fix: (fixer: Fixer) => [fixer.replaceTextRange([node.range[0], literal.range[0]], prefix), ...(members ?? []).filter(({ readonly }) => !readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')), fixer.replaceTextRange([literal.range[1], node.range[1]], wrap ? ')' : '')],
                                }
                              : {}),
                      },
                  ]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReadonlyWrapper };
