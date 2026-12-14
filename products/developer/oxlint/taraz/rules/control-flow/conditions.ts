import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHEN = { Effect: ['when'] };
const TESTED = { Array: ['filter'], Option: ['filter', 'liftPredicate'], Result: ['liftPredicate'] };
const COMPARISONS = new Set<ESTree.BinaryOperator>(['<', '>', '<=', '>=', '==', '!=', '===', '!==', 'in', 'instanceof']);
const INVERSE = new Map<ESTree.BinaryOperator, string>([
    ['==', '!='],
    ['!=', '=='],
    ['===', '!=='],
    ['!==', '==='],
]);
const ABSENT = new Map([
    ['Array', '[]'],
    ['Option', 'Option.none()'],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBoolean = (test: ESTree.Expression): boolean => (test.type === 'BinaryExpression' && COMPARISONS.has(test.operator)) || (test.type === 'UnaryExpression' && test.operator === '!') || (test.type === 'LogicalExpression' && isBoolean(test.left) && isBoolean(test.right));

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = Rule.family(import.meta.url, {
    'no-empty-object-spread': {
        type: 'suggestion',
        description: 'Omit optional properties without allocating an empty fallback object',
        messages: { empty: { fix: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' } },
        check: {
            SpreadElement: (node, { sourceCode }) => {
                const choice = node.parent.type === 'ObjectExpression' && node.argument.type === 'ConditionalExpression' ? node.argument : undefined;
                const isEmpty = (arm: ESTree.Expression): boolean => arm.type === 'ObjectExpression' && arm.properties.length === 0;
                const holds = choice !== undefined && isEmpty(choice.alternate);
                const test = holds ? undefined : choice?.test;
                const opposite = test?.type === 'BinaryExpression' ? INVERSE.get(test.operator) : undefined;
                const operator = test?.type === 'BinaryExpression' ? sourceCode.getFirstTokenBetween(test.left, test.right, ({ value }) => value === test.operator) : null;
                const negated = test?.type === 'UnaryExpression' && isBoolean(test.argument) ? test.argument : undefined;
                const inverted = test === undefined || opposite === undefined || operator === null ? undefined : Edits.substitute(sourceCode, test, [operator], opposite);
                const inverse = negated ?? inverted ?? (test === undefined ? undefined : { type: 'UnaryExpression' as const, range: test.range, text: `!(${sourceCode.getText(test)})` });
                return choice !== undefined && (holds || isEmpty(choice.consequent)) ? [{ node, messageId: 'empty', to: isBoolean(choice.test) ? Edits.to(sourceCode, choice, '$test && $fields', { $test: inverse ?? choice.test, $fields: holds ? choice.consequent : choice.alternate }) : undefined }] : [];
            },
        },
    },
    'no-lifted-condition': {
        type: 'suggestion',
        description: 'Report an already-held condition lifted solely to decide whether to run an effect or keep a value',
        messages: {
            when: { fix: '`{{test}}` already decides whether to run this effect. Choose the effect or `Effect.void` directly' },
            ignored: { fix: 'The predicate returns the same condition for every input. Choose on that condition directly, preserving evaluation of the input' },
        },
        check: {
            Program: (_, { sourceCode }) => [
                Members.uses(sourceCode, WHEN).flatMap((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const [effect] = step?.rest ?? [];
                    const test = effect?.type === 'CallExpression' && effect.arguments.length === 1 && Members.is(sourceCode, effect.callee, { Effect: ['succeed'] }) ? effect.arguments[0] : undefined;
                    const use = step === undefined ? undefined : Pipes.result(sourceCode, step.node).parent;
                    return step?.subject?.type === 'Identifier' && test !== undefined && test.type !== 'SpreadElement' && use?.type === 'YieldExpression' && use.delegate && use.parent.type === 'ExpressionStatement'
                        ? [{ node: step.node, messageId: 'when', captures: { $effect: step.subject, $test: test }, to: '$test ? $effect : Effect.void' }]
                        : [];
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
                    const bound = application !== undefined && definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < application.range[0] && Scopes.isFixed(variable);
                    const ignored = (condition?.type === 'Literal' && typeof condition.value === 'boolean') || bound || Members.is(sourceCode, test, { Function: ['constFalse', 'constTrue'] });
                    const array = Members.is(sourceCode, member, { Array: ['filter'] });
                    const owner = Members.of(sourceCode, member);
                    const absent = ABSENT.get(owner?.module ?? '');
                    return application !== undefined && subject !== undefined && subject.type !== 'SpreadElement' && ignored && (!array || Scopes.array(sourceCode, subject, 'fresh'))
                        ? [
                              {
                                  node: application,
                                  messageId: 'ignored',
                                  ...(condition?.type === 'Identifier' && subject.type === 'Identifier' && { captures: { $test: condition, $input: subject }, to: absent === undefined ? undefined : `$test ? ${owner?.name === 'filter' ? '$input' : 'Option.some($input)'} : ${absent}` }),
                              },
                          ]
                        : [];
                }),
            ],
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
