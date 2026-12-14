import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GUARDS = { Option: ['isNone', 'isSome'], Result: ['isFailure', 'isSuccess'], Exit: ['isFailure', 'isSuccess'] };
const FAILURES = new Map([
    ['Result', 'failure'],
    ['Exit', 'cause'],
]);
const ABSENCE = new Map([
    ['fromUndefinedOr', '=== undefined'],
    ['fromNullOr', '=== null'],
    ['fromNullishOr', '== null'],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const options = Rule.family(import.meta.url, {
    'no-guarded-unwrap': {
        type: 'suggestion',
        description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
        messages: {
            unwrapped: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`',
            direct: 'Read the value or its fallback with `{{module}}.{{method}}({{subject}})`',
        },
        members: [
            [
                GUARDS,
                (guard, { sourceCode }) => {
                    const node = Nodes.call(guard);
                    const subject = node?.arguments[0];
                    const member = Members.of(sourceCode, guard);
                    const test = node?.parent.type === 'UnaryExpression' && node.parent.operator === '!' ? node.parent : node;
                    const ternary = test?.parent.type === 'ConditionalExpression' && test.parent.test === test ? test.parent : undefined;
                    const successTest = member?.name === 'isSome' || member?.name === 'isSuccess';
                    const [success, failure] = successTest === (test === node) ? [ternary?.consequent, ternary?.alternate] : [ternary?.alternate, ternary?.consequent];
                    const variable = subject === undefined || success === undefined || failure === undefined || Nodes.isSuspended(sourceCode, success) || Nodes.isSuspended(sourceCode, failure) ? undefined : Scopes.resolve(sourceCode, subject);
                    const present = member?.module === 'Result' ? 'success' : 'value';
                    const absent = member === undefined ? undefined : FAILURES.get(member.module);
                    const payload = variable?.references
                        .filter(({ identifier }) => (success !== undefined && Nodes.contains(success, identifier)) || (failure !== undefined && Nodes.contains(failure, identifier)))
                        .map(({ identifier }) => {
                            const field = success !== undefined && Nodes.contains(success, identifier) ? present : absent;
                            const { parent } = identifier;
                            return field !== undefined && parent.type === 'MemberExpression' && parent.object === identifier && Nodes.key(parent) === field ? { field, access: parent } : undefined;
                        });
                    const first = payload?.[0];
                    const direct = first?.access === success && member?.module !== 'Exit';
                    const isUndefined = failure !== undefined && Scopes.isGlobal(sourceCode, failure, 'undefined');
                    const choosesFallback = direct && (isUndefined || (failure?.type === 'Literal' && failure.value === null));
                    return member !== undefined && subject !== undefined && ternary !== undefined && first !== undefined && payload?.every((held) => held !== undefined) === true && variable?.references.every((reference) => reference.init || !reference.isWrite()) === true
                        ? [{ node: ternary, messageId: choosesFallback ? 'direct' : 'unwrapped', data: { guard: sourceCode.getText(guard), subject: sourceCode.getText(subject), field: first.field, module: member.module, method: isUndefined ? 'getOrUndefined' : 'getOrNull' } }]
                        : [];
                },
            ],
        ],
    },
    'prefer-undefined-or': {
        type: 'suggestion',
        description: 'Report a temporary `Option` around a value already using `undefined` or `null` for absence',
        messages: {
            coalesce: 'Option.fromNullishOr already treats null and undefined as absent. Drop the redundant fallback',
            wrapped: 'The `Option` lives for one match. Call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`',
            mapped: 'The `Option` lives for one projection. Call `UndefinedOr.map({{value}}, project)`',
            direct: 'The `Option` round trip returns `{{value}}` unchanged',
            nullish: 'The `Option` round trip only normalizes absence. Test `{{value}}` with `{{absent}}` and choose `{{fallback}}` for the absent case',
            fallback: 'The `Option` lives for one fallback. Choose the supplied fallback when `{{value}}` satisfies `{{absent}}`, keeping it lazy',
            presence: 'The `Option` lives for one presence test. Compare `{{value}}` directly with `{{comparison}}`',
        },
        members: [
            [
                { Option: [...ABSENCE.keys()] },
                (member, { sourceCode }) => {
                    const step = Pipes.applied(sourceCode, member);
                    const next = step === undefined ? undefined : Pipes.next(sourceCode, step.node);
                    const option = Members.of(sourceCode, next?.callee);
                    const from = Members.of(sourceCode, member)?.name ?? '';
                    const input = step?.subject;
                    const coalesces = input?.type === 'LogicalExpression' && input.operator === '??' && ((input.right.type === 'Literal' && input.right.value === null) || Scopes.isGlobal(sourceCode, input.right, 'undefined')) && Members.isCore(sourceCode, member, { Option: ['fromNullishOr'] });
                    const absent = ABSENCE.get(from);
                    const fallback = option?.name === 'getOrNull' ? 'null' : 'undefined';
                    const comparison = option?.name === 'isSome' ? absent?.replace('==', '!=') : absent;
                    const terminal = next === undefined || option?.name !== 'map' ? undefined : Pipes.next(sourceCode, next.node);
                    const projected = terminal?.rest.length === 0 && Members.is(sourceCode, terminal.callee, { Option: ['getOrUndefined'] });
                    const unary = next?.rest.length === 0;
                    const binary = next?.rest.length === 1 && next.rest[0]?.type !== 'SpreadElement';
                    const unwrap = unary && (option?.name === 'getOrUndefined' || option?.name === 'getOrNull');
                    const selected = (
                        [
                            [unwrap && absent === `=== ${fallback}`, 'direct'],
                            [unwrap, 'nullish'],
                            [unary && (option?.name === 'isSome' || option?.name === 'isNone'), 'presence'],
                            [binary && option?.name === 'getOrElse', 'fallback'],
                            [binary && from === 'fromUndefinedOr' && option?.name === 'match', 'wrapped'],
                            [binary && from === 'fromUndefinedOr' && projected, 'mapped'],
                        ] as const
                    ).find(([matches]) => matches)?.[1];
                    const roundTrip =
                        step?.subject !== undefined && step.subject.type !== 'SpreadElement' && step.rest.length === 0 && (step.node.type !== 'CallExpression' || !step.node.optional) && next?.node.parent?.type !== 'ChainExpression' && option?.module === 'Option' && selected !== undefined
                            ? [{ node: step.node, messageId: selected, data: { value: sourceCode.getText(step.subject), fallback, absent, comparison } }]
                            : [];
                    return [roundTrip, input !== undefined && coalesces && roundTrip.length === 0 ? [{ node: input, messageId: 'coalesce' }] : []];
                },
            ],
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { options };
