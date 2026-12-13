import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHEN = { Effect: ['when'] };
const TESTED = { Array: ['filter'], Option: ['filter', 'liftPredicate'], Result: ['liftPredicate'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLiftedCondition = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an already-held condition lifted solely to decide whether to run an effect or keep a value',
    messages: {
        when: '`{{test}}` already decides whether to run this effect. Choose the effect or `Effect.void` directly',
        ignored: 'The predicate returns the same condition for every input. Choose on that condition directly, preserving evaluation of the input',
    },
    check: {
        Program: (_, { sourceCode }) => [
            Members.uses(sourceCode, WHEN).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const [effect] = step?.rest ?? [];
                const test = effect?.type === 'CallExpression' && effect.arguments.length === 1 && Members.is(sourceCode, effect.callee, { Effect: ['succeed'] }) ? effect.arguments[0] : undefined;
                const use = step === undefined ? undefined : Pipes.result(sourceCode, step.node).parent;
                return step?.subject?.type === 'Identifier' && test !== undefined && test.type !== 'SpreadElement' && use?.type === 'YieldExpression' && use.delegate && use.parent.type === 'ExpressionStatement' ? [{ node: step.node, messageId: 'when', data: { test: sourceCode.getText(test) } }] : [];
            }),
            Members.uses(sourceCode, TESTED).flatMap((member) => {
                const call = Nodes.call(member);
                const test = call?.arguments.at(Members.is(sourceCode, member, { Result: ['liftPredicate'] }) ? -2 : -1);
                const returned = Nodes.isCallable(test) && test.params.every(({ type }) => type === 'Identifier') && Scopes.isUnread(sourceCode, test) ? Nodes.returned(test) : undefined;
                const constant = test?.type === 'CallExpression' && Members.is(sourceCode, test.callee, { Function: ['constant'] }) ? test.arguments[0] : undefined;
                const condition = returned ?? constant;
                const variable = condition?.type === 'Identifier' ? Scopes.resolve(sourceCode, condition) : undefined;
                const definition = Scopes.definition(variable);
                const ignored =
                    typeof Scopes.value(sourceCode, condition)?.value === 'boolean' ||
                    (definition !== undefined && definition.type !== 'ImportBinding' && variable?.references.every((reference) => reference.init || !reference.isWrite()) === true) ||
                    Members.is(sourceCode, test, { Function: ['constFalse', 'constTrue'] });
                return call !== undefined && ignored ? [{ node: call, messageId: 'ignored' }] : [];
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLiftedCondition };
