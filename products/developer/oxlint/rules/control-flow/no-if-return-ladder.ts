import { defineRule, type ESTree } from '@oxlint/plugins';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MINIMUM = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValueReturnIf = (statement: ESTree.Statement): statement is ESTree.IfStatement => {
    if (statement.type !== 'IfStatement' || statement.alternate !== null) {
        return false;
    }
    if (statement.consequent.type === 'BlockStatement') {
        const [only, ...rest] = statement.consequent.body;
        return rest.length === 0 && only?.type === 'ReturnStatement' && only.argument !== null && only.argument.type !== 'YieldExpression';
    }
    return statement.consequent.type === 'ReturnStatement' && statement.consequent.argument !== null && statement.consequent.argument.type !== 'YieldExpression';
};

const runLength = (statements: readonly ESTree.Statement[], start: number): number => {
    const current = statements[start];
    return current !== undefined && isValueReturnIf(current) ? 1 + runLength(statements, start + 1) : 0;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noIfReturnLadder = defineRule({
    meta: {
        type: 'suggestion',
        messages: {
            ladder: '{{count}} consecutive `if` statements return values directly, replace the ladder with `Match`, a ternary, `Option`, or a lookup table',
        },
    },
    create: (context) => ({
        BlockStatement: ({ body }) =>
            body.forEach((statement, index) => {
                const prior = body[index - 1];
                if (!isValueReturnIf(statement) || (prior !== undefined && isValueReturnIf(prior))) {
                    return;
                }
                const count = runLength(body, index);
                if (count >= MINIMUM) {
                    context.report({ node: statement, messageId: 'ladder', data: { count } });
                }
            }),
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIfReturnLadder };
