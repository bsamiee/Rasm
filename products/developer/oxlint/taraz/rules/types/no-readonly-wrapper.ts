import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReadonlyWrapper = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report `Readonly<{ … }>` in place of `readonly` members',
    fixable: 'code',
    messages: { wrapped: 'Write `readonly` on each member in place of `Readonly<{ … }>`' },
    check: {
        'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1][typeArguments.params.0.type="TSTypeLiteral"]': (node, { sourceCode }) => {
            const literal = node.type === 'TSTypeReference' ? node.typeArguments?.params[0] : undefined;
            const members = literal?.type === 'TSTypeLiteral' ? literal.members.filter(Nodes.is('TSPropertySignature', 'TSIndexSignature')) : [];
            return node.type === 'TSTypeReference' && literal?.type === 'TSTypeLiteral' && members.length === literal.members.length && Scopes.isGlobal(sourceCode, node.typeName, 'Readonly')
                ? [
                      {
                          node,
                          messageId: 'wrapped',
                          fix: sourceCode.getCommentsInside(node).every((comment) => comment.range[0] >= literal.range[0] && comment.range[1] <= literal.range[1])
                              ? (fixer) => [
                                    fixer.removeRange([node.range[0], literal.range[0]]),
                                    ...members.filter(({ readonly }) => !readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                                    fixer.removeRange([literal.range[1], node.range[1]]),
                                ]
                              : undefined,
                      },
                  ]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReadonlyWrapper };
