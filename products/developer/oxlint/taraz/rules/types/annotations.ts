import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { defineRules } from '#/define-rules';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAssertion = Nodes.is('TSAsExpression', 'TSTypeAssertion');
const chained = (node: ESTree.TSAsExpression | ESTree.TSTypeAssertion) => !Nodes.isConst(node.typeAnnotation) && isAssertion(node.expression) && !isAssertion(node.parent) && { node, messageId: 'chain' as const };

// --- [COMPOSITION] ---------------------------------------------------------------------

const annotations = defineRules(import.meta.url, {
    'no-chained-assertion': { type: 'problem', description: 'Report a sequence of type assertions on a single value', messages: { chain: 'An intermediate assertion hides the original type. Check the value at its boundary or correct the receiving type' }, check: { TSAsExpression: chained, TSTypeAssertion: chained } },
    'no-erased-literal': {
        type: 'problem',
        description: 'Preserve the inferred fields of a local literal',
        messages: { erased: { fix: 'Remove the broad annotation. Let the literal supply its keys and use satisfies to check a required contract' } },
        check: {
            VariableDeclarator: (declarator) => {
                const node = Nodes.as(Nodes.annotation(Nodes.constant(declarator)?.id), 'TSUnknownKeyword', 'TSObjectKeyword');
                return node !== undefined && Nodes.is('ObjectExpression', 'ArrayExpression')(declarator.init) && { node, messageId: 'erased', to: [{ range: node.parent.range, text: '' }] };
            },
        },
    },
    'no-readonly-wrapper': {
        type: 'problem',
        description: 'Report `Readonly` around an inline array or tuple type',
        messages: { sequence: { fix: 'Write the array or tuple as `readonly` directly' } },
        check: {
            'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1]': (node, program) => {
                const reference = Nodes.as(node, 'TSTypeReference');
                const sequence = program.isGlobal(reference?.typeName, 'Readonly') ? reference?.typeArguments?.params[0] : undefined;
                const isMarked = sequence?.type === 'TSTypeOperator' && sequence.operator === 'readonly';
                const [open, close] = Nodes.owner(node, 'TSArrayType', 'elementType') !== undefined || Nodes.owner(node, 'TSIndexedAccessType', 'objectType') !== undefined ? ['(', ')'] : ['', ''];
                return (
                    (isMarked || sequence?.type === 'TSArrayType' || sequence?.type === 'TSTupleType') && {
                        node,
                        messageId: 'sequence',
                        to: [
                            { range: [node.range[0], sequence.range[0]], text: `${open}${isMarked ? '' : 'readonly '}` },
                            { range: [sequence.range[1], node.range[1]], text: close },
                        ],
                    }
                );
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { annotations };
