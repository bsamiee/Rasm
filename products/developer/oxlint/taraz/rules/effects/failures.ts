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

const bound = (sourceCode: SourceCode, node: ESTree.Node | null | undefined, kind: 'count' | 'duration'): Limit => {
    const known = Scopes.value(sourceCode, node);
    const value = known?.value;
    const duration = kind === 'duration';
    const indefinite = value === Infinity || (duration && (value === 'Infinity' || Members.is(sourceCode, Scopes.origin(sourceCode, node), { Duration: ['infinity'] })));
    const absent = node === null || (known !== undefined && value === undefined) ? 'open' : undefined;
    const finite = typeof value === 'number' || (duration && typeof value === 'string') ? 'finite' : 'unknown';
    return indefinite ? 'ineffective' : (absent ?? finite);
};

const select = (order: readonly Limit[], values: readonly Limit[]): Limit => order.find((limit) => values.includes(limit)) ?? 'unknown';

const schedule = (sourceCode: SourceCode, node: ESTree.Node | null | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): Limit => {
    const origin = Scopes.origin(sourceCode, node);
    const held = origin === undefined || seen.has(origin) ? undefined : origin;
    const active = held === undefined ? seen : new Set([...seen, held]);
    const read = (expression: ESTree.Node | null | undefined) => schedule(sourceCode, expression, active);
    const apply = (stage: ESTree.Node | undefined, incoming?: Limit): Limit => {
        const operation = Members.of(sourceCode, Nodes.head(stage));
        const name = operation?.module === 'Schedule' ? operation.name : undefined;
        const [first, second] = stage?.type === 'CallExpression' ? stage.arguments : [];
        const previous = () => incoming ?? read(first);
        const argument = incoming === undefined ? second : first;
        const normalized = name === 'during' ? 'duration' : 'count';
        const measured = name === 'recurs' || name === 'during' ? bound(sourceCode, first, normalized) : undefined;
        const perpetual = name !== undefined && PERSISTENT.has(name) ? 'open' : undefined;
        const fixed = name === 'once' ? 'finite' : perpetual;
        const branches = name === 'min' || name === 'max' ? Scopes.origin(sourceCode, first, 'unescaped') : undefined;
        const merged = branches?.type === 'ArrayExpression' ? select(name === 'min' ? LAST : FIRST, branches.elements.map(read)) : undefined;
        const sequential = name === 'concat' || name === 'concatResult' ? select(LAST, [previous(), read(argument)]) : undefined;
        const cap = name === 'upTo' ? select(FIRST, [bound(sourceCode, Scopes.property(sourceCode, argument, 'times'), 'count'), bound(sourceCode, Scopes.property(sourceCode, argument, 'duration'), 'duration')]) : undefined;
        const limited = cap === undefined ? undefined : select(FIRST, [previous(), cap === 'open' ? 'ineffective' : cap]);
        const carry = name !== undefined && PRESERVES_STOP.has(name) ? previous() : 'unknown';
        return fixed ?? measured ?? merged ?? sequential ?? limited ?? carry;
    };
    const [start, ...steps] = Pipes.steps(sourceCode, held);
    return start === undefined ? apply(held) : steps.reduce((incoming, step) => apply(Scopes.origin(sourceCode, step), incoming), read(start));
};
const selection = (sourceCode: SourceCode, node: ESTree.Node, branch = false): ESTree.Expression | undefined => {
    const pair = node.type === 'LogicalExpression' && node.operator === '||' ? node : undefined;
    const left = pair === undefined ? undefined : selection(sourceCode, pair.left);
    const right = pair === undefined ? undefined : selection(sourceCode, pair.right);
    const same = left !== undefined && right !== undefined && Nodes.equal(sourceCode, left, right);
    const equality = node.type === 'BinaryExpression' && (node.operator === '===' || (branch && node.operator === '!==')) && [node.left, node.right].some((value) => value.type === 'Literal' && typeof value.value === 'string');
    const single = equality ? Nodes.tagSubject(node) : undefined;
    return same ? left : single;
};

const dispatch = (node: ESTree.Node, { sourceCode }: { readonly sourceCode: SourceCode }) => {
    const control = node.type === 'SwitchStatement' || ((node.parent?.type === 'IfStatement' || node.parent?.type === 'ConditionalExpression') && node.parent.test === node);
    const tagged = node.type === 'SwitchStatement' && node.cases.some(({ test }) => test?.type === 'Literal' && typeof test.value === 'string');
    const subject = tagged ? Nodes.tagSubject(node) : selection(sourceCode, node, control);
    const nested = subject?.type === 'MemberExpression' && Nodes.key(subject) === 'reason';
    const input = nested ? subject.object : subject;
    const handler = input?.type === 'Identifier' ? Nodes.closest(node, Nodes.isCallable) : undefined;
    const call = handler?.parent;
    const operation = call?.type === 'CallExpression' && Members.isCore(sourceCode, call.callee, { Effect: ['catch', 'catchIf'] }) ? call : undefined;
    const argument = operation?.arguments.at(-1);
    const conditional = Members.of(sourceCode, operation?.callee)?.name === 'catchIf';
    const selected = conditional && handler !== undefined && operation?.arguments.at(-2) === handler && Nodes.returned(handler) === node;
    const parameter = handler?.params[0];
    const binding = input === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, input))?.name;
    const unpacked = parameter?.type === 'ObjectPattern' && parameter.properties.some((field) => field.type === 'Property' && Nodes.key(field) === 'reason' && field.value === binding);
    return handler !== undefined && (selected || (control && !conditional && argument === handler)) && binding !== undefined && (parameter === binding || unpacked) ? [{ node, messageId: nested || unpacked ? ('reason' as const) : ('tag' as const) }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const failures = Rule.family(import.meta.url, {
    'no-error-alias-in-failure': {
        type: 'problem',
        description: 'Report native errors hidden behind a local binding in an Effect failure',
        messages: { error: 'Use a tagged domain error for a recoverable failure or retain the underlying error as the cause of an existing error type' },
        members: [
            [
                { Effect: ['fail'] },
                (member, { sourceCode }) => {
                    const value = Nodes.call(member)?.arguments[0];
                    const creation = Scopes.origin(sourceCode, value);
                    const callee = creation?.type === 'NewExpression' || creation?.type === 'CallExpression' ? creation.callee : undefined;
                    const constructor = Scopes.origin(sourceCode, callee);
                    return value !== undefined && constructor !== undefined && (creation !== value || constructor !== callee) && Scopes.isGlobal(sourceCode, constructor, 'Error') && Members.isCore(sourceCode, member, { Effect: ['fail'] }) ? [{ node: value, messageId: 'error' }] : [];
                },
            ],
        ],
    },
    'no-ineffective-retry-limit': {
        type: 'problem',
        description: 'Report retry limits that allow indefinite attempts or leave the exhaustion handler unreachable',
        messages: {
            ineffective: 'This retry limit still allows unlimited attempts. Cap the attempt count or elapsed time, or use an explicitly indefinite schedule',
            unreachable: 'This schedule never exhausts, so this fallback is unreachable. Bound the schedule to reach the fallback, or use `Effect.retry` for an indefinite retry',
        },
        members: [
            [
                RETRY,
                (named, { sourceCode }) => {
                    const call = Nodes.call(named);
                    const hasFallback = Members.is(sourceCode, named, { Effect: ['retryOrElse'] });
                    const policy = call?.arguments[call.arguments.length > (hasFallback ? 2 : 1) ? 1 : 0];
                    const options = Scopes.origin(sourceCode, policy, 'unescaped');
                    const configured = Scopes.property(sourceCode, options, 'schedule');
                    const hasPredicate = Scopes.property(sourceCode, options, 'while') !== null || Scopes.property(sourceCode, options, 'until') !== null;
                    const cap = options?.type === 'ObjectExpression' ? select(FIRST, [configured === null ? 'open' : schedule(sourceCode, configured), bound(sourceCode, Scopes.property(sourceCode, options, 'times'), 'count'), hasPredicate ? 'unknown' : 'open']) : schedule(sourceCode, policy);
                    const unreachable = hasFallback && (cap === 'open' || cap === 'ineffective');
                    const messageId = unreachable ? 'unreachable' : 'ineffective';
                    return policy !== undefined && (unreachable || cap === 'ineffective') ? [{ node: policy, messageId }] : [];
                },
            ],
        ],
    },
    'prefer-tagged-handler': {
        type: 'suggestion',
        description: 'Select tagged failures through Effect error handlers',
        messages: {
            tag: 'Select the error with Effect.catchTag or Effect.catchTags and preserve the fallback for other failures',
            reason: 'Select the nested error with Effect.catchReason or Effect.catchReasons and preserve unmatched reasons',
        },
        check: { BinaryExpression: dispatch, LogicalExpression: dispatch, SwitchStatement: dispatch },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { failures };
