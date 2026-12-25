import { Nodes } from '#/ast/nodes';
import { recurrence } from '#/ast/recurrence';
import { defineRules } from '#/define-rules';

// --- [COMPOSITION] ---------------------------------------------------------------------

const errors = defineRules(import.meta.url, {
    'no-error-alias-in-failure': {
        type: 'problem',
        description: 'Report native errors hidden behind a local binding in an Effect failure',
        messages: { error: 'Use a tagged domain error for a recoverable failure or retain the underlying error as the cause of an existing error type' },
        uses: { Effect: ['fail'] },
        member: (member, program) => {
            const value = Nodes.call(member)?.arguments[0];
            const creation = program.origin(value);
            const callee = Nodes.as(creation, 'NewExpression', 'CallExpression')?.callee;
            const constructor = program.origin(callee);
            return value !== undefined && (creation !== value || constructor !== callee) && program.isGlobal(constructor, 'Error') && { node: value, messageId: 'error' };
        },
    },
    'no-ineffective-retry-limit': {
        type: 'problem',
        description: 'Report retry limits that allow indefinite attempts or leave the exhaustion handler unreachable',
        messages: {
            ineffective: 'This retry limit still allows unlimited attempts. Cap the attempt count or elapsed time, or use an explicitly indefinite schedule',
            unreachable: 'This schedule never exhausts, so this fallback is unreachable. Bound the schedule to reach the fallback, or use `Effect.retry` for an indefinite retry',
        },
        uses: { Effect: ['retry', 'retryOrElse'], HttpClient: ['retry', 'retryTransient'], Stream: ['retry'] },
        member: (member, program) => {
            const args = Nodes.call(member)?.arguments ?? [];
            const hasFallback = program.is(member, { Effect: ['retryOrElse'] });
            const node = args[args.length > (hasFallback ? 2 : 1) ? 1 : 0];
            const end = recurrence(program, node);
            const isUnreachable = hasFallback && end === 'open';
            return node !== undefined && (isUnreachable || end === 'ineffective') && { node, messageId: hasFallback ? 'unreachable' : 'ineffective' };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errors };
