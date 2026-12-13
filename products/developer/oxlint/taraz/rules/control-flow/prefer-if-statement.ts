import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARMED = { Array: ['match'], Option: ['andThen', 'flatMap', 'map', 'match', 'tap'], UndefinedOr: ['map', 'match'] };
const EMPTY = new Map([
    ['Array', 'onEmpty'],
    ['Option', 'onNone'],
    ['UndefinedOr', 'onUndefined'],
]);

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
                const declared = Members.of(sourceCode, member);
                const absent = declared?.name === 'match' ? EMPTY.get(declared.module) : undefined;
                const empty = absent === undefined ? undefined : Scopes.property(sourceCode, step?.rest[0], absent);
                const returned = Nodes.returned(empty);
                const isEmpty = Members.is(sourceCode, empty, { Function: ['constUndefined', 'constVoid'] }) || (Nodes.isCallable(empty) && empty.body?.type === 'BlockStatement' && empty.body.body.length === 0) || (returned !== undefined && Scopes.isGlobal(sourceCode, returned, 'undefined'));
                return step !== undefined && isDropped(sourceCode, step.node) && (isEmpty || absent === undefined) ? [{ node: step.node, messageId: 'statement' }] : [];
            }),
            Members.uses(sourceCode, { Function: ['constVoid'] }).flatMap(({ parent }) => {
                const call = parent?.type === 'ConditionalExpression' ? Nodes.call(parent) : undefined;
                return call !== undefined && isDropped(sourceCode, call) ? [{ node: call, messageId: 'statement' }] : [];
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferIfStatement };
