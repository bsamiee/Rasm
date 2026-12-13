import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Limit = 'finite' | 'open' | 'ineffective' | 'unknown';
type Operation = { readonly sourceCode: SourceCode; readonly args: readonly ESTree.Node[]; readonly read: (node: ESTree.Node | undefined) => Limit; readonly previous: () => Limit };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RETRY = { Effect: ['retry', 'retryOrElse'], HttpClient: ['retry', 'retryTransient'], Stream: ['retry'] };
const PERSISTENT = new Set(['exponential', 'fibonacci', 'fixed', 'forever', 'linear', 'spaced', 'windowed']);
const PRESERVES_STOP = new Set(['addDelay', 'as', 'asVoid', 'jittered', 'map', 'modifyDelay', 'passthrough']);
const LIMIT_ORDER = ['finite', 'unknown', 'ineffective', 'open'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const limit = (sourceCode: SourceCode, node: ESTree.Node | undefined, duration: boolean): Limit => {
    const known = Scopes.value(sourceCode, node);
    const value = known?.value;
    const resolved = node === undefined ? undefined : Scopes.initializer(sourceCode, node);
    const infinity = value === Infinity || (duration && (value === 'Infinity' || Members.is(sourceCode, resolved ?? node, { Duration: ['infinity'] })));
    const measured = typeof value === 'number' || (duration && typeof value === 'string');
    const absent = node === undefined || (known !== undefined && value === undefined);
    const bounded = measured ? 'finite' : undefined;
    const otherwise = absent ? 'open' : 'unknown';
    return infinity ? 'ineffective' : (bounded ?? otherwise);
};

const firstStop = (limits: readonly Limit[]): Limit => LIMIT_ORDER.find((state) => limits.includes(state)) ?? 'open';

const lastStop = (limits: readonly Limit[]): Limit => (limits.some((value) => value === 'open' || value === 'ineffective') ? 'open' : ((['unknown', 'finite'] as const).find((state) => limits.includes(state)) ?? 'unknown'));

const fields = (node: ESTree.Node | undefined): ReadonlyMap<string, ESTree.Node> | undefined => {
    const entries =
        node?.type === 'ObjectExpression'
            ? node.properties.map((entry) => {
                  const key = Nodes.key(entry);
                  return entry.type === 'Property' && key !== undefined && key !== '__proto__' && entry.kind === 'init' && !entry.method ? ([key, entry.value] as const) : undefined;
              })
            : undefined;
    return entries?.every((entry) => entry !== undefined) === true ? new Map(entries) : undefined;
};

const aggregate = ({ args: [branches], read }: Operation, stop: (limits: readonly Limit[]) => Limit): Limit => (branches?.type === 'ArrayExpression' && branches.elements.length > 0 ? stop(branches.elements.map((entry) => read(entry ?? undefined))) : 'unknown');

const SCHEDULES = new Map<string, (operation: Operation) => Limit>([
    [
        'upTo',
        ({ sourceCode, args, previous }) => {
            const stated = fields(args.at(-1));
            const limits = [limit(sourceCode, stated?.get('times'), false), limit(sourceCode, stated?.get('duration'), true)];
            const cap = limits.every((state) => state === 'open') ? 'ineffective' : firstStop(limits);
            return firstStop([previous(), stated === undefined ? 'unknown' : cap]);
        },
    ],
    ['recurs', ({ sourceCode, args: [count] }) => limit(sourceCode, count, false)],
    ['during', ({ sourceCode, args: [time] }) => limit(sourceCode, time, true)],
    ['min', (operation) => aggregate(operation, lastStop)],
    ['max', (operation) => aggregate(operation, firstStop)],
    ['concat', ({ args, previous, read }) => lastStop([previous(), read(args.at(-1))])],
    ['once', () => 'finite'],
]);

const schedule = (sourceCode: SourceCode, node: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): Limit => {
    const held = node === undefined ? undefined : Nodes.unwrap(node);
    const current = held !== undefined && !seen.has(held) ? held : undefined;
    const initializer = current === undefined ? undefined : Scopes.initializer(sourceCode, current);
    const [start, ...steps] = Pipes.steps(sourceCode, current);
    const read = (expression: ESTree.Node | undefined) => schedule(sourceCode, expression, seen);
    const apply = (stage: ESTree.Node | undefined, incoming?: Limit): Limit => {
        const op = Members.of(sourceCode, Nodes.head(stage));
        const name = op?.module === 'Schedule' ? op.name : '';
        const args = stage?.type === 'CallExpression' ? stage.arguments : [];
        const previous = () => incoming ?? read(args[0]);
        const supported = SCHEDULES.get(name)?.({ sourceCode, args, read, previous });
        const carried = PRESERVES_STOP.has(name) ? previous() : 'unknown';
        return PERSISTENT.has(name) ? 'open' : (supported ?? carried);
    };
    const initial = initializer === undefined || current === undefined ? apply(current) : schedule(sourceCode, initializer, new Set([...seen, current]));
    return start === undefined ? initial : steps.reduce((incoming, step) => apply(step, incoming), read(start));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noIneffectiveRetryLimit = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report retry limits that allow indefinite attempts or leave the exhaustion handler unreachable',
    messages: {
        ineffective: 'This retry limit still allows unlimited attempts. Cap the attempt count or elapsed time, or use an explicitly indefinite schedule',
        unreachable: 'This schedule never exhausts, so this fallback is unreachable. Bound the schedule to reach the fallback, or use `Effect.retry` for an indefinite retry',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, RETRY).flatMap((named) => {
                const call = Nodes.call(named);
                const hasFallback = Members.is(sourceCode, named, { Effect: ['retryOrElse'] });
                const policy = call?.arguments[call.arguments.length > (hasFallback ? 2 : 1) ? 1 : 0];
                const options = fields(policy);
                const configured = options?.get('schedule');
                const cap = options === undefined ? schedule(sourceCode, policy) : firstStop([configured === undefined ? 'open' : schedule(sourceCode, configured), limit(sourceCode, options.get('times'), false), options.has('while') || options.has('until') ? 'unknown' : 'open']);
                const unreachable = hasFallback && (cap === 'open' || cap === 'ineffective');
                const messageId = unreachable ? 'unreachable' : 'ineffective';
                return policy !== undefined && (unreachable || cap === 'ineffective') ? [{ node: policy, messageId }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIneffectiveRetryLimit };
