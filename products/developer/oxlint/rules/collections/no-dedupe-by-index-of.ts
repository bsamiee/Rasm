import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EQUALITY = new Set(['==', '===', '!=', '!==']);
const SEARCH = new Set(['findIndex', 'findLastIndex', 'indexOf', 'lastIndexOf']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDedupeByIndexOf = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report deduplication by searching the list for each element',
    messages: {
        scan: '`filter` searches the list again for each element and never matches `NaN`, use `Array.dedupe`, or `Array.groupBy` to keep repeats',
    },
    check: {
        CallExpression: ({ callee, arguments: [first, second] }, { sourceCode }) => {
            const callback = Nodes.isCallable(first) ? first : second;
            const test = Nodes.key(callee) === 'filter' ? Nodes.returned(callback) : undefined;
            const [, index] = Nodes.isCallable(callback) ? callback.params : [];
            return test?.type === 'BinaryExpression' &&
                EQUALITY.has(test.operator) &&
                [
                    [test.left, test.right],
                    [test.right, test.left],
                ].some(([position, search]) => search?.type === 'CallExpression' && search.arguments.length === 1 && SEARCH.has(Nodes.key(search.callee) ?? '') && position !== undefined && Scopes.reads(Scopes.declared(sourceCode, index)).includes(position))
                ? [{ node: callee, messageId: 'scan' }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDedupeByIndexOf };
