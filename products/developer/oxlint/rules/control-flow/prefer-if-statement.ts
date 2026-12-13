import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EMPTY_ARMS = ['onNone', 'onUndefined', 'onEmpty'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferIfStatement = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a match or map whose absent arm does nothing around a side effect', recommended: 'recommended' },
        messages: {
            statement: 'The present arm runs a side effect and the absent one does nothing, choose between the effect and `Effect.void` with `Option.match` or a ternary, and in a host callback returning nothing test the value in an `if` statement',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isDropped = (node: ESTree.Node): boolean => {
            const { parent } = node;
            const isLastStep = parent?.type === 'CallExpression' && Nodes.key(parent.callee) === 'pipe' && parent.arguments.at(-1) === node;
            return parent?.type === 'ExpressionStatement' || (isLastStep && isDropped(parent));
        };
        return {
            Program: () => {
                const arms = Members.uses(sourceCode, { Option: ['andThen', 'flatMap', 'map', 'match', 'tap'], UndefinedOr: ['map', 'match'], Array: ['match'] }).flatMap((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const empty = EMPTY_ARMS.map((name) => Nodes.property(step?.rest[0], name)).find((arm) => arm !== undefined);
                    const isVoid = Members.is(sourceCode, empty, { Function: ['constVoid'] }) || (Nodes.isCallable(empty) && empty.body?.type === 'BlockStatement' && empty.body.body.length === 0);
                    const isUndefined = Members.is(sourceCode, empty, { Function: ['constUndefined'] }) || Nodes.isUndefined(Nodes.returned(empty));
                    return step !== undefined && (isVoid || (isDropped(step.node) && (isUndefined || Nodes.key(member) !== 'match'))) ? [step.node] : [];
                });
                const called = Members.uses(sourceCode, { Function: ['constVoid'] }).flatMap(({ parent }) => (parent?.type === 'ConditionalExpression' && parent.parent.type === 'CallExpression' && parent.parent.callee === parent ? [parent.parent] : []));
                [...arms, ...called].forEach((node) => context.report({ node, messageId: 'statement' }));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferIfStatement };
