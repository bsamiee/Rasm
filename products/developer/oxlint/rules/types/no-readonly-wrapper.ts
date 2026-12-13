import type { ESTree } from '@oxlint/plugins';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReadonlyWrapper = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report `Readonly<{ … }>` in place of `readonly` members',
    fixable: 'code',
    messages: { wrapped: 'Write `readonly` on each member in place of `Readonly<{ … }>`' },
    check: {
        'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1][typeArguments.params.0.type="TSTypeLiteral"]': (node: ESTree.TSTypeReference & { readonly typeArguments: { readonly params: readonly [ESTree.TSTypeLiteral] } }, { sourceCode }) => {
            const [literal] = node.typeArguments.params;
            const cuts = [literal.range[0], ...literal.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map(({ range }) => range[0]), literal.range[1]];
            const isFixable = literal.members.every(({ type }) => type !== 'TSMethodSignature');
            return [
                {
                    node,
                    messageId: 'wrapped',
                    fix: isFixable
                        ? Rule.replace(
                              sourceCode,
                              node,
                              cuts
                                  .slice(0, -1)
                                  .map((start, position) => sourceCode.text.slice(start, cuts[position + 1]))
                                  .join('readonly '),
                          )
                        : undefined,
                },
            ];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReadonlyWrapper };
