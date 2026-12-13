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
const PERSISTENT = new Set(['exponential', 'fibonacci', 'fixed', 'forever', 'identity', 'linear', 'spaced', 'windowed']);
const PRESERVES_STOP = new Set(['addDelay', 'as', 'asVoid', 'jittered', 'map', 'modifyDelay', 'passthrough']);
const FIRST = ['finite', 'unknown', 'ineffective', 'open'] as const;
const LAST = ['ineffective', 'open', 'unknown', 'finite'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const count = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Limit => {
    const known = Scopes.value(sourceCode, node);
    return known?.value === Infinity ? 'ineffective' : typeof known?.value === 'number' ? 'finite' : node === null || (known !== undefined && known.value === undefined) ? 'open' : 'unknown';
};

const duration = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Limit => {
    const known = Scopes.value(sourceCode, node);
    return known?.value === 'Infinity' || Members.is(sourceCode, Scopes.origin(sourceCode, node), { Duration: ['infinity'] })
        ? 'ineffective'
        : typeof known?.value === 'string'
          ? 'finite'
          : count(sourceCode, node);
};

const select = (order: readonly Limit[], values: readonly Limit[]): Limit => order.find((limit) => values.includes(limit)) ?? 'unknown';

const schedule = (sourceCode: SourceCode, node: ESTree.Node | null | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): Limit => {
    const held = Scopes.origin(sourceCode, node);
    const active = held === undefined ? seen : new Set([...seen, held]);
    const read = (expression: ESTree.Node | null | undefined) => schedule(sourceCode, expression, active);
    const apply = (stage: ESTree.Node | undefined, incoming?: Limit): Limit => {
        const operation = Members.of(sourceCode, Nodes.head(stage));
        const name = operation?.module === 'Schedule' ? operation.name : undefined;
        const [first, second] = stage?.type === 'CallExpression' ? stage.arguments : [];
        const previous = () => incoming ?? read(first);
        const argument = incoming === undefined ? second : first;
        const branches = name === 'min' || name === 'max' ? Scopes.origin(sourceCode, first, 'unescaped') : undefined;
        const limits = {
            upTo: () => {
                const cap = select(FIRST, [count(sourceCode, Scopes.property(sourceCode, argument, 'times')), duration(sourceCode, Scopes.property(sourceCode, argument, 'duration'))]);
                return select(FIRST, [previous(), cap === 'open' ? 'ineffective' : cap]);
            },
            recurs: () => count(sourceCode, first),
            during: () => duration(sourceCode, first),
            min: () => select(LAST, branches?.type === 'ArrayExpression' ? branches.elements.map(read) : []),
            max: () => select(FIRST, branches?.type === 'ArrayExpression' ? branches.elements.map(read) : []),
            concat: () => select(LAST, [previous(), read(argument)]),
            once: () => 'finite',
        } satisfies Readonly<Record<string, () => Limit>>;
        const selected = name === 'concatResult' ? 'concat' : name;
        return selected !== undefined && Object.hasOwn(limits, selected)
            ? limits[selected as keyof typeof limits]()
            : name !== undefined && PERSISTENT.has(name)
              ? 'open'
              : name !== undefined && PRESERVES_STOP.has(name) ? previous() : 'unknown';
    };
    const [start, ...steps] = Pipes.steps(sourceCode, held);
    return held === undefined || seen.has(held) ? 'unknown' : start === undefined ? apply(held) : steps.reduce((incoming, step) => apply(Scopes.origin(sourceCode, step), incoming), read(start));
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
                const options = Scopes.origin(sourceCode, policy, 'unescaped');
                const configured = Scopes.property(sourceCode, options, 'schedule');
                const hasPredicate = Scopes.property(sourceCode, options, 'while') !== null || Scopes.property(sourceCode, options, 'until') !== null;
                const cap = options?.type !== 'ObjectExpression'
                    ? schedule(sourceCode, policy)
                    : select(FIRST, [configured === null ? 'open' : schedule(sourceCode, configured), count(sourceCode, Scopes.property(sourceCode, options, 'times')), hasPredicate ? 'unknown' : 'open']);
                const unreachable = hasFallback && (cap === 'open' || cap === 'ineffective');
                const messageId = unreachable ? 'unreachable' : 'ineffective';
                return policy !== undefined && (unreachable || cap === 'ineffective') ? [{ node: policy, messageId }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIneffectiveRetryLimit };
