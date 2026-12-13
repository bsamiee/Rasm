import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRangeByLastIndex = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report `Array.range(0, n - 1)`, which yields `[0]` for an empty list',
    messages: {
        range: '`Array.range` holds at least one element, so an empty list gives `[0]`, use `Array.makeBy` on a length known to be positive or `globalThis.Array.from({ length })`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Array: ['range'] }).flatMap((member) => {
                const call = Nodes.call(member);
                const [first, last] = call?.arguments ?? [];
                return call !== undefined && Scopes.value(sourceCode, first)?.value === 0 && last?.type === 'BinaryExpression' && last.operator === '-' && Scopes.value(sourceCode, last.right)?.value === 1 ? [{ node: call, messageId: 'range' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRangeByLastIndex };
