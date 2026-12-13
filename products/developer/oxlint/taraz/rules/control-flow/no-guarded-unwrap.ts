import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GUARDS = { Option: ['isNone', 'isSome'], Result: ['isFailure', 'isSuccess'], Exit: ['isFailure', 'isSuccess'] };
const FAILURES = new Map([
    ['Result', 'failure'],
    ['Exit', 'cause'],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGuardedUnwrap = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
    messages: {
        unwrapped: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`',
        direct: 'Read the value or its fallback with `{{module}}.{{method}}({{subject}})`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, GUARDS).flatMap((guard) => {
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
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGuardedUnwrap };
