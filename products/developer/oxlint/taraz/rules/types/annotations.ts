import type { ESTree, Fixer } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertion = Nodes.is('TSAsExpression', 'TSTypeAssertion');
const chain = (node: ESTree.TSAsExpression | ESTree.TSTypeAssertion) => {
    const { expression, typeAnnotation, parent } = node;
    return !Nodes.isConst(typeAnnotation) && assertion(expression) && !assertion(parent) ? [{ node, messageId: 'chain' as const }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const annotations = Rule.family(import.meta.url, {
    'no-chained-assertion': { type: 'problem', description: 'Report a sequence of type assertions on a single value', messages: { chain: 'An intermediate assertion hides the original type. Check the value at its boundary or correct the receiving type' }, check: { TSAsExpression: chain, TSTypeAssertion: chain } },
    'no-erased-literal': {
        type: 'problem',
        description: 'Preserve the inferred fields of a local literal',
        messages: { erased: { fix: 'Remove the broad annotation. Let the literal supply its keys and use satisfies to check a required contract' } },
        check: {
            VariableDeclarator: (node) => {
                const type = node.id.typeAnnotation?.typeAnnotation;
                return Nodes.constant(node) !== undefined && (type?.type === 'TSUnknownKeyword' || type?.type === 'TSObjectKeyword') && (node.init?.type === 'ObjectExpression' || node.init?.type === 'ArrayExpression') ? [{ node: type, messageId: 'erased', to: (fixer: Fixer) => fixer.remove(type.parent) }] : [];
            },
        },
    },
    'no-readonly-wrapper': {
        type: 'problem',
        description: 'Report `Readonly` around an inline array or tuple type',
        messages: { sequence: { fix: 'Write the array or tuple as `readonly` directly' } },
        check: {
            'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1]': (node, { sourceCode }) => {
                const sequence = node.type === 'TSTypeReference' && Scopes.isGlobal(sourceCode, node.typeName, 'Readonly') ? node.typeArguments?.params[0] : undefined;
                const marked = sequence?.type === 'TSTypeOperator' && sequence.operator === 'readonly';
                const wrap = node.parent?.type === 'TSArrayType' || (node.parent?.type === 'TSIndexedAccessType' && node.parent.objectType === node);
                return sequence?.type === 'TSArrayType' || sequence?.type === 'TSTupleType' || marked
                    ? [
                          {
                              node,
                              messageId: 'sequence',
                              to: (fixer: Fixer) =>
                                  sourceCode.getCommentsInside(node).every((comment) => Nodes.contains(sequence, comment)) ? [fixer.replaceTextRange([node.range[0], sequence.range[0]], (wrap ? '(' : '') + (marked ? '' : 'readonly ')), fixer.replaceTextRange([sequence.range[1], node.range[1]], wrap ? ')' : '')] : null,
                          },
                      ]
                    : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { annotations };
