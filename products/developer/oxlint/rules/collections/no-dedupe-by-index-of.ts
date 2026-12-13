import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EQUALITY = /^[!=]==?$/u;
const SEARCH = new Set(['findIndex', 'indexOf']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSearch = (node: ESTree.Node) => node.type === 'CallExpression' && node.arguments.length === 1 && SEARCH.has(Nodes.key(node.callee) ?? '');

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDedupeByIndexOf = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report deduplication by searching the list for each element', recommended: 'recommended' },
        messages: {
            scan: '`filter` searches the list again for each element and never matches `NaN`, use `Array.dedupe`, or `Array.groupBy` to keep repeats',
        },
    },
    create: (context) => ({
        CallExpression: ({ callee, arguments: [first, second] }) => {
            const callback = first !== undefined && Nodes.isCallable(first) ? first : second;
            const test = Nodes.key(callee) === 'filter' ? Nodes.returned(callback) : undefined;
            const [, index] = Nodes.isCallable(callback) ? callback.params : [];
            const isPosition = (node: ESTree.Node) => index?.type === 'Identifier' && node.type === 'Identifier' && node.name === index.name;
            if (test?.type === 'BinaryExpression' && EQUALITY.test(test.operator) && ((isPosition(test.left) && isSearch(test.right)) || (isSearch(test.left) && isPosition(test.right)))) {
                context.report({ node: callee, messageId: 'scan' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDedupeByIndexOf };
