import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertion = Nodes.is('TSAsExpression', 'TSTypeAssertion');
const chain = (node: ESTree.TSAsExpression | ESTree.TSTypeAssertion) => {
    const { expression, typeAnnotation, parent } = node;
    const literal = typeAnnotation.type === 'TSTypeReference' && typeAnnotation.typeName.type === 'Identifier' && typeAnnotation.typeName.name === 'const';
    return !literal && assertion(expression) && !assertion(parent) ? [{ node, messageId: 'chain' as const }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noChainedAssertion = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a sequence of type assertions on a single value',
    messages: { chain: 'An intermediate assertion hides the original type. Check the value at its boundary or correct the receiving type' },
    check: { TSAsExpression: chain, TSTypeAssertion: chain },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noChainedAssertion };
