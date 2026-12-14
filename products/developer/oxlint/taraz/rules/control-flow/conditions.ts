import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHEN = { Effect: ['when'] };
const TESTED = { Array: ['filter'], Option: ['filter', 'liftPredicate'], Result: ['liftPredicate'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = Rule.family(import.meta.url, {
    'no-empty-object-spread': {
        type: 'suggestion',
        description: 'Omit optional properties without allocating an empty fallback object',
        messages: { empty: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' },
        check: {
            SpreadElement: (node) => {
                const choice = node.parent.type === 'ObjectExpression' && node.argument.type === 'ConditionalExpression' ? node.argument : undefined;
                return choice !== undefined && [choice.consequent, choice.alternate].some((arm) => arm.type === 'ObjectExpression' && arm.properties.length === 0) ? [{ node, messageId: 'empty' }] : [];
            },
        },
    },
    'no-lifted-condition': {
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
                    const step = Pipes.applied(sourceCode, member);
                    const call = Nodes.call(step?.node);
                    const extra = Members.is(sourceCode, member, { Result: ['liftPredicate'] }) ? 1 : 0;
                    const direct = step?.rest.length === extra + 1 ? step.subject : undefined;
                    const curried = call?.arguments.length === 1 && step?.rest.length === extra ? call.arguments[0] : undefined;
                    const subject = direct ?? curried;
                    const test = curried === undefined ? step?.rest[0] : Nodes.call(member)?.arguments[0];
                    const returned = Nodes.isCallable(test) && test.params.every(({ type }) => type === 'Identifier') && Scopes.isUnread(sourceCode, test) ? Nodes.returned(test) : undefined;
                    const constant = test?.type === 'CallExpression' && Members.is(sourceCode, test.callee, { Function: ['constant'] }) ? test.arguments[0] : undefined;
                    const condition = returned ?? constant;
                    const variable = condition?.type === 'Identifier' ? Scopes.resolve(sourceCode, condition) : undefined;
                    const definition = Scopes.definition(variable);
                    const application = call ?? step?.node;
                    const bound = application !== undefined && definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < application.range[0] && variable?.references.every((reference) => reference.init || !reference.isWrite()) === true;
                    const ignored = (condition?.type === 'Literal' && typeof condition.value === 'boolean') || bound || Members.is(sourceCode, test, { Function: ['constFalse', 'constTrue'] });
                    const array = Members.is(sourceCode, member, { Array: ['filter'] });
                    return application !== undefined && subject !== undefined && subject.type !== 'SpreadElement' && ignored && (!array || Scopes.array(sourceCode, subject, 'fresh')) ? [{ node: application, messageId: 'ignored' }] : [];
                }),
            ],
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
