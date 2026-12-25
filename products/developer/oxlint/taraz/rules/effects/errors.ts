import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const PERSISTENT = new Set(['exponential', 'fibonacci', 'fixed', 'forever', 'identity', 'linear', 'spaced', 'windowed']);
const PRESERVES_STOP = new Set(['addDelay', 'as', 'asVoid', 'jittered', 'map', 'modifyDelay', 'passthrough']);
const FIRST = ['finite', 'unknown', 'ineffective', 'open'] as const;
const LAST = ['ineffective', 'open', 'unknown', 'finite'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Limit = (typeof FIRST)[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const select = (order: readonly Limit[], values: readonly Limit[]): Limit => order.find((limit) => values.includes(limit)) ?? 'unknown';

const bound = (program: Program, node: Site): Limit => {
    const known = program.value(node);
    const isAbsent = node === null || (known !== undefined && known.value === undefined);
    const stated = typeof known?.value === 'number' || typeof known?.value === 'string' ? 'finite' : 'unknown';
    const limit = isAbsent ? 'open' : stated;
    return program.isIndefinite(node) ? 'ineffective' : limit;
};

const schedule = (program: Program, node: Site): Limit =>
    program.fold<Limit>([node], 'Schedule', 'unknown', ({ name, args, rest, previous, again }) => {
        const branches = () => Nodes.as(program.origin(args[0], 'unescaped'), 'ArrayExpression')?.elements.map(again) ?? [];
        const joined = () => select(LAST, [previous(), again(rest[0])]);
        const measured = () => bound(program, args[0]);
        const limits: Partial<Record<string, () => Limit>> = {
            once: () => 'finite',
            recurs: measured,
            during: measured,
            min: () => select(LAST, branches()),
            max: () => select(FIRST, branches()),
            concat: joined,
            concatResult: joined,
            upTo: () => {
                const cap = select(
                    FIRST,
                    ['times', 'duration'].map((field) => bound(program, program.property(rest[0], field))),
                );
                return select(FIRST, [previous(), cap === 'open' ? 'ineffective' : cap]);
            },
        };
        const carried = PRESERVES_STOP.has(name) ? previous : undefined;
        return PERSISTENT.has(name) ? 'open' : ((limits[name] ?? carried)?.() ?? 'unknown');
    });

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
            const policy = args[args.length > (hasFallback ? 2 : 1) ? 1 : 0];
            const options = Nodes.as(program.origin(policy, 'unescaped'), 'ObjectExpression');
            const field = (name: string) => program.property(options, name);
            const isTested = field('while') !== null || field('until') !== null;
            const cap = options === undefined ? schedule(program, policy) : select(FIRST, [field('schedule') === null ? 'open' : schedule(program, field('schedule')), bound(program, field('times')), isTested ? 'unknown' : 'open']);
            const isUnreachable = hasFallback && (cap === 'open' || cap === 'ineffective');
            return policy !== undefined && (isUnreachable || cap === 'ineffective') && { node: policy, messageId: isUnreachable ? 'unreachable' : 'ineffective' };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errors };
