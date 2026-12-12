import { defineRule, type ESTree } from '@oxlint/plugins';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MINIMUM = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValueReturnIf = (statement: ESTree.Statement): statement is ESTree.IfStatement => {
    const consequent = statement.type === 'IfStatement' && statement.alternate === null ? statement.consequent : undefined;
    const blockSingle = consequent?.type === 'BlockStatement' && consequent.body.length === 1 ? consequent.body[0] : undefined;
    const body = consequent?.type === 'BlockStatement' ? blockSingle : consequent;
    return body?.type === 'ReturnStatement' && body.argument !== null && body.argument.type !== 'YieldExpression';
};

const groupLadders = (statements: readonly ESTree.Statement[]) => {
    const [runs, active] = statements.reduce<readonly [readonly { readonly node: ESTree.IfStatement; readonly count: number }[], { readonly node: ESTree.IfStatement; readonly count: number } | undefined]>(
        ([completed, current], statement) => {
            const hit = isValueReturnIf(statement) ? statement : undefined;
            const flush = current !== undefined && current.count >= MINIMUM ? completed.concat(current) : completed;
            const extended = current === undefined ? undefined : { ...current, count: current.count + 1 };
            return hit === undefined ? [flush, undefined] : [completed, extended ?? { node: hit, count: 1 }];
        },
        [[], undefined],
    );
    return active !== undefined && active.count >= MINIMUM ? runs.concat(active) : runs;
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
        BlockStatement: ({ body }) => groupLadders(body).forEach(({ node, count }) => context.report({ node, messageId: 'ladder', data: { count } })),
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIfReturnLadder };
