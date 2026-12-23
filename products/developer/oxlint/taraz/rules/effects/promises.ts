import type { ESTree, Fixer, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);
const PUBLISHES = { Queue: ['end', 'endUnsafe', 'fail', 'failCause', 'failCauseUnsafe', 'failUnsafe', 'offer', 'offerAll', 'offerAllUnsafe', 'offerUnsafe'] };
const OPTIONS = new Map([
    ['fs/promises', new Map([['readFile', 1]])],
    [
        'timers/promises',
        new Map([
            ['setTimeout', 2],
            ['setImmediate', 1],
            ['wait', 1],
        ]),
    ],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const signalField = (sourceCode: SourceCode, expression: ESTree.Node | undefined): ESTree.Node | null | undefined => {
    const signal = Scopes.property(sourceCode, expression, 'signal');
    const value = Scopes.value(sourceCode, signal);
    return value !== undefined && value.value === undefined ? null : signal;
};

const requestSignal = (sourceCode: SourceCode, input: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | null | undefined => {
    const request = Scopes.origin(sourceCode, input);
    const constructor = request?.type === 'NewExpression' ? Scopes.origin(sourceCode, request.callee) : undefined;
    const type = Scopes.annotation(sourceCode, request);
    const isUrl = request?.type === 'TemplateLiteral' || typeof Scopes.value(sourceCode, request)?.value === 'string' || type?.type === 'TSStringKeyword' || (type?.type === 'TSTypeReference' && Scopes.isUrl(sourceCode, type.typeName)) || Scopes.urlInput(sourceCode, request) !== undefined;
    const options = request?.type === 'NewExpression' && constructor !== undefined && Scopes.isGlobal(sourceCode, constructor, 'Request') ? signalField(sourceCode, request.arguments[1]) : undefined;
    const inherited = options === null && request?.type === 'NewExpression' && !seen.has(request) ? requestSignal(sourceCode, request.arguments[0], new Set([...seen, request])) : options;
    return isUrl ? null : inherited;
};

const effectiveSignal = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): ESTree.Node | undefined => {
    const origin = Scopes.origin(sourceCode, node);
    const elements = origin?.type === 'MemberExpression' && origin.computed && origin.object.type === 'ArrayExpression' ? origin.object.elements : undefined;
    const index = origin?.type === 'MemberExpression' ? Scopes.value(sourceCode, origin.property)?.value : undefined;
    const element = elements !== undefined && typeof index === 'number' && !elements.some((value) => value?.type === 'SpreadElement') ? elements[index] : undefined;
    return origin?.type === 'SequenceExpression' ? effectiveSignal(sourceCode, origin.expressions.at(-1)) : (element ?? origin);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const promises = Rule.family(import.meta.url, {
    'no-async-function': {
        type: 'problem',
        description: 'Report an async function, apart from an async generator passed to a call the options name as taking a stream',
        messages: { declared: 'An async function runs its steps outside Effect, return an Effect built with `Effect.gen` and bridge each promise through `Effect.tryPromise`' },
        schema: [{ type: 'object', properties: { streams: { type: 'object', additionalProperties: { type: 'array', items: { type: 'string' } } } }, additionalProperties: false }],
        defaultOptions: [{ streams: {} }],
        check: {
            ':matches(ArrowFunctionExpression, FunctionDeclaration, FunctionExpression)[async=true]': (node: ESTree.ArrowFunctionExpression | ESTree.Function, { options: [held], sourceCode }) => {
                const call = node.generator && node.parent.type === 'CallExpression' && node.parent.arguments.some((argument) => argument === node) ? node.parent : undefined;
                const streams = typeof held === 'object' && held !== null && !Array.isArray(held) ? held['streams'] : undefined;
                const events = call?.callee.type === 'Identifier' && typeof streams === 'object' && streams !== null && !Array.isArray(streams) ? streams[call.callee.name] : undefined;
                const event = Scopes.value(sourceCode, call?.arguments[0])?.value;
                return Array.isArray(events) && typeof event === 'string' && events.includes(event) ? [] : [{ node, messageId: 'declared' }];
            },
        },
    },
    'no-promise-in-callback': {
        type: 'problem',
        description: 'Report a promise settled by hand into an effect callback',
        messages: { settled: 'A promise is settled into the callback by hand, return it from `Effect.tryPromise`, or feed `Stream.fromAsyncIterable` or `Queue.into`' },
        uses: { Effect: ['callback'], Stream: ['callback'] },
        member: (member, { sourceCode }) => {
            const [register] = Nodes.call(member)?.arguments ?? [];
            const effect = Members.is(sourceCode, member, { Effect: ['callback'] });
            const reads = Nodes.isCallable(register) ? Scopes.reads(Scopes.declared(sourceCode, register.params[0])) : [];
            const settling = reads
                .flatMap((read) => Scopes.uses(sourceCode, read))
                .flatMap((read) => {
                    const operation = read.parent?.type === 'CallExpression' ? read.parent : undefined;
                    const callsResume = effect && operation?.callee === read;
                    const passesResume = effect && operation?.arguments.some((argument) => argument === read) === true;
                    const publishes = !effect && operation?.arguments[0] === read && Members.is(sourceCode, operation.callee, PUBLISHES);
                    const callback = callsResume || publishes ? Nodes.closest(read, Nodes.isCallable) : undefined;
                    return [passesResume ? operation : undefined, callback?.parent];
                });
            return [...new Set(settling.filter(Nodes.is('CallExpression')))].flatMap((node) => (SETTLERS.has(Nodes.key(node.callee) ?? '') ? [{ node, messageId: 'settled' }] : []));
        },
    },
    'require-abort-signal': {
        type: 'problem',
        description: 'Require supported Promise APIs to observe the signal from the owning Effect',
        messages: {
            dropped: { suggest: 'Pass the Effect callback’s `AbortSignal` to this `{{name}}` call so interruption cancels its work.' },
            defaulted: 'Declare an ordinary first parameter without a default so Effect supplies a signal to `{{name}}`.',
            timeout: { suggest: 'A timeout or winning peer can stop waiting for `{{name}}` while its work continues. Pass the Effect callback’s `AbortSignal` to cancel the operation.' },
        },
        uses: { Effect: ['promise', 'tryPromise'] },
        member: (member, { sourceCode }) => {
            const bridge = Nodes.call(member);
            const slot = bridge?.arguments[0];
            const evaluate = Scopes.origin(sourceCode, slot);
            const callback = Nodes.isCallable(evaluate) || evaluate?.type === 'Identifier' ? evaluate : Scopes.origin(sourceCode, Scopes.property(sourceCode, slot, 'try'));
            const body = callback?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, callback))?.node : callback;
            const cancellable = bridge !== undefined && Pipes.canCancel(sourceCode, bridge);
            const parameter = Nodes.isCallable(body) ? body.params.find((held) => held.type !== 'Identifier' || held.name !== 'this') : undefined;
            const given = parameter?.type === 'RestElement' ? parameter.argument : parameter;
            const binding = given?.type === 'AssignmentPattern' ? given.left : given;
            const reads = Scopes.declared(sourceCode, binding)?.references.filter((held) => held.isRead()) ?? [];
            return bridge === undefined || !Nodes.isCallable(body) || body.body === null
                ? []
                : Nodes.all(sourceCode, body.body, { matches: Nodes.is('CallExpression'), enters: Nodes.isOwn })
                      .filter(Nodes.is('CallExpression'))
                      .flatMap((node) => {
                          const callee = Scopes.origin(sourceCode, node.callee);
                          const isFetch = callee !== undefined && Scopes.isGlobal(sourceCode, callee, 'fetch');
                          const operation = isFetch ? undefined : Scopes.builtin(sourceCode, callee);
                          const parameterIndex = operation === undefined ? undefined : OPTIONS.get(operation.source)?.get(operation.name);
                          const index = isFetch ? 1 : parameterIndex;
                          const name = isFetch ? 'fetch' : operation?.name;
                          const options = index === undefined ? undefined : signalField(sourceCode, node.arguments[index]);
                          const signal = options === null && isFetch ? requestSignal(sourceCode, node.arguments[0]) : options;
                          const supplied = effectiveSignal(sourceCode, signal);
                          const forwarded = supplied !== undefined && reads.some(({ identifier }) => Nodes.contains(supplied, identifier));
                          const factory = supplied?.type === 'CallExpression' && supplied.callee.type === 'MemberExpression' ? supplied.callee : undefined;
                          const standalone = factory !== undefined && Nodes.key(factory) === 'timeout' && Scopes.isGlobal(sourceCode, factory.object, 'AbortSignal');
                          const missing = signal === null || Scopes.value(sourceCode, supplied)?.value === null;
                          const uncancelled = missing || (signal !== undefined && (!forwarded || standalone));
                          const label = given?.type === 'Identifier' ? given.name : 'signal';
                          const held = index === undefined ? undefined : node.arguments[index];
                          const last = node.arguments.at(-1);
                          const field = label === 'signal' ? label : `signal: ${label}`;
                          const final = held?.type === 'ObjectExpression' && !held.properties.some((property) => Nodes.key(property) === 'signal') ? held.properties.at(-1) : undefined;
                          const canDeclare = parameter === undefined ? Nodes.contains(bridge, body) && !Scopes.binds(sourceCode.getScope(node), 'signal') : given === parameter;
                          const canPass = signal === null && missing && canDeclare && (final !== undefined || (held === undefined && last !== undefined && node.arguments.length === index));
                          const timeout = cancellable ? 'timeout' : 'dropped';
                          const messageId = (parameter?.type === 'AssignmentPattern' || parameter?.type === 'RestElement') && forwarded ? 'defaulted' : timeout;
                          return name !== undefined && (missing || (cancellable && uncancelled) || messageId === 'defaulted') && !node.arguments.some(Nodes.is('SpreadElement'))
                              ? [
                                    {
                                        node,
                                        messageId,
                                        data: { name },
                                        to: canPass
                                            ? (fixer: Fixer) => {
                                                  const close = parameter === undefined ? sourceCode.getFirstToken(body, { filter: ({ value }) => value === ')' }) : null;
                                                  return [...(close === null ? [] : [fixer.insertTextBefore(close, label)]), ...(final === undefined ? [] : [fixer.insertTextAfter(final, `, ${field}`)]), ...(final === undefined && last !== undefined ? [fixer.insertTextAfter(last, `, { ${field} }`)] : [])];
                                              }
                                            : undefined,
                                    },
                                ]
                              : [];
                      });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { promises };
