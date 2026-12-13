import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Limit = 'finite' | 'open' | 'ineffective' | 'unknown';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RETRY = { Effect: ['retry', 'retryOrElse'], HttpClient: ['retry', 'retryTransient'], Stream: ['retry'] };
const PERSISTENT = new Set(['exponential', 'fibonacci', 'fixed', 'linear', 'spaced', 'windowed']);
const PRESERVES_STOP = new Set(['addDelay', 'as', 'asVoid', 'jittered', 'map', 'mapInput', 'modifyDelay', 'passthrough', 'tap', 'tapInput', 'tapOutput']);
const LIMITING_KEYS = new Set(['times', 'duration']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const limit = (sourceCode: SourceCode, node: ESTree.Node | undefined, duration: boolean): Limit => {
    const known = Scopes.value(sourceCode, node);
    const value = known?.value;
    const infinity = value === Infinity || (duration && (value === 'Infinity' || Members.is(sourceCode, node, { Duration: ['infinity'] })));
    return infinity ? 'ineffective' : typeof value === 'number' || (duration && typeof value === 'string') ? 'finite' : node === undefined || (known !== undefined && value === undefined) ? 'open' : 'unknown';
};

const firstStop = (limits: readonly Limit[]): Limit =>
    limits.includes('finite') ? 'finite' : limits.includes('unknown') ? 'unknown' : limits.includes('ineffective') ? 'ineffective' : 'open';

const lastStop = (limits: readonly Limit[]): Limit =>
    limits.some((value) => value === 'open' || value === 'ineffective') ? 'open' : limits.includes('unknown') ? 'unknown' : 'finite';

const fields = (node: ESTree.Node | undefined): ReadonlyMap<string, ESTree.Node> | undefined =>
    node?.type === 'ObjectExpression' && node.properties.every((entry) => entry.type === 'Property' && Nodes.key(entry) !== undefined && entry.kind === 'init' && !entry.method)
        ? new Map(node.properties.flatMap((entry) => entry.type === 'Property' && Nodes.key(entry) !== undefined ? [[Nodes.key(entry) ?? '', entry.value] as const] : []))
        : undefined;

const restrict = (sourceCode: SourceCode, input: Limit, options: ESTree.Node | undefined): Limit => {
    const stated = fields(options);
    const attempts = limit(sourceCode, stated?.get('times'), false);
    const duration = limit(sourceCode, stated?.get('duration'), true);
    const cap = stated === undefined ? 'unknown' : [...stated.keys()].some((key) => LIMITING_KEYS.has(key)) ? firstStop([attempts, duration]) : 'ineffective';
    return firstStop([input, cap]);
};

const schedule = (sourceCode: SourceCode, node: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): Limit => {
    const held = node === undefined ? undefined : Nodes.unwrap(node);
    const initializer = held === undefined ? undefined : Scopes.initializer(sourceCode, held);
    const [start, ...steps] = Pipes.steps(sourceCode, held);
    const op = Members.of(sourceCode, Nodes.head(held));
    const [subject, ...rest] = held?.type === 'CallExpression' ? held.arguments : [];
    return held === undefined || seen.has(held)
        ? 'unknown'
        : initializer !== undefined
          ? schedule(sourceCode, initializer, new Set([...seen, held]))
          : start === undefined
            ? operation(sourceCode, op?.module === 'Schedule' ? op.name : undefined, subject, rest, seen)
            : steps.reduce<Limit>((incoming, step) => {
                  const op = Members.of(sourceCode, Nodes.head(step));
                  return operation(sourceCode, op?.module === 'Schedule' ? op.name : undefined, undefined, step.type === 'CallExpression' ? step.arguments : [], seen, incoming);
              }, schedule(sourceCode, start, seen));
};

const operation = (sourceCode: SourceCode, name: string | undefined, subject: ESTree.Node | undefined, rest: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node>, incoming?: Limit): Limit => {
    const input = () => incoming ?? schedule(sourceCode, subject, seen);
    return name === 'upTo' ? restrict(sourceCode, input(), rest[0])
        : name === 'recurs' || name === 'during' ? limit(sourceCode, subject, name === 'during')
        : name === 'forever' || name === 'identity' || PERSISTENT.has(name ?? '') ? 'open'
        : name === 'once' ? 'finite'
        : (name === 'min' || name === 'max') && subject?.type === 'ArrayExpression' && subject.elements.length > 0
          ? (name === 'min' ? lastStop : firstStop)(subject.elements.map((entry) => schedule(sourceCode, entry ?? undefined, seen)))
        : name === 'concat' ? lastStop([input(), schedule(sourceCode, rest[0], seen)])
        : PRESERVES_STOP.has(name ?? '') ? input()
        : 'unknown';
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
                const policy = call?.arguments[(call.arguments.length > (hasFallback ? 2 : 1)) ? 1 : 0];
                const options = fields(policy);
                const configured = options?.get('schedule');
                const cap = options === undefined
                    ? schedule(sourceCode, policy)
                    : firstStop([
                        configured === undefined ? 'open' : schedule(sourceCode, configured),
                        limit(sourceCode, options.get('times'), false),
                        options.has('while') || options.has('until') ? 'unknown' : 'open',
                    ]);
                return policy === undefined ? []
                    : hasFallback && (cap === 'open' || cap === 'ineffective') ? [{ node: policy, messageId: 'unreachable' }]
                    : cap === 'ineffective' ? [{ node: policy, messageId: 'ineffective' }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIneffectiveRetryLimit };
