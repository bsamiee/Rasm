import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARMED = { Array: ['match'], Option: ['andThen', 'flatMap', 'map', 'match', 'tap'], UndefinedOr: ['map', 'match'] };
const MATCHES = { Array: ['match'], Option: ['match'], UndefinedOr: ['match'] };
const EMPTY = ['onNone', 'onUndefined', 'onEmpty'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDropped = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const { parent } = node;
    return parent?.type === 'ExpressionStatement' || (parent !== null && Pipes.steps(sourceCode, parent).at(-1) === node && isDropped(sourceCode, parent));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferIfStatement = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a match or map whose absent arm does nothing around a side effect',
    messages: {
        statement: 'The present arm runs a side effect and the absent one does nothing, choose between the effect and `Effect.void` with `Option.match` or a ternary, and in a host callback returning nothing test the value in one `if` with no `else`',
    },
    check: {
        Program: (_, { sourceCode }) => [
            Members.uses(sourceCode, ARMED).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const empty = EMPTY.values()
                    .map((name) => Nodes.property(step?.rest[0], name))
                    .find((arm) => arm !== undefined);
                const isVoid = Members.is(sourceCode, empty, { Function: ['constVoid'] }) || (Nodes.isCallable(empty) && empty.body?.type === 'BlockStatement' && empty.body.body.length === 0);
                const isUndefined = Members.is(sourceCode, empty, { Function: ['constUndefined'] }) || Nodes.isUndefined(Nodes.returned(empty));
                return step !== undefined && (isVoid || (isDropped(sourceCode, step.node) && (isUndefined || !Members.is(sourceCode, member, MATCHES)))) ? [{ node: step.node, messageId: 'statement' }] : [];
            }),
            Members.uses(sourceCode, { Function: ['constVoid'] }).flatMap(({ parent }) => {
                const call = parent?.type === 'ConditionalExpression' ? Nodes.call(parent) : undefined;
                return call === undefined ? [] : [{ node: call, messageId: 'statement' }];
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferIfStatement };
