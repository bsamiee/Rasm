import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);
const PUBLISHES = { Queue: ['end', 'endUnsafe', 'fail', 'failCause', 'failCauseUnsafe', 'failUnsafe', 'offer', 'offerAll', 'offerAllUnsafe', 'offerUnsafe'] };
const OPTIONS: Partial<Record<string, Partial<Record<string, number>>>> = { events: { once: 2 }, 'fs/promises': { readFile: 1, writeFile: 2 }, 'stream/promises': { finished: 1 }, 'timers/promises': { setImmediate: 1, setTimeout: 2, wait: 1 } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const signalOf = (program: Program, options: Site): ReturnType<Program['property']> => {
    const signal = program.property(options, 'signal');
    const known = program.value(signal);
    return known !== undefined && known.value === undefined ? null : signal;
};

const requested = (program: Program, input: Site): ReturnType<typeof signalOf> =>
    Nodes.acyclic<ReturnType<typeof signalOf>>(undefined, (given, again) => {
        const origin = program.origin(given);
        const type = program.annotation(origin);
        const request = origin?.type === 'NewExpression' && program.isGlobal(program.origin(origin.callee), 'Request') ? origin : undefined;
        const isUrl = origin?.type === 'TemplateLiteral' || typeof program.value(origin)?.value === 'string' || type?.type === 'TSStringKeyword' || (type?.type === 'TSTypeReference' && program.isUrl(type.typeName)) || program.urlInput(origin) !== undefined;
        const own = request && signalOf(program, request.arguments[1]);
        const inherited = own === null ? again(request?.arguments[0]) : own;
        return isUrl ? null : inherited;
    })(input);

const supplied = (program: Program, node: Site): ESTree.Node | undefined => {
    const origin = program.origin(node);
    const elements = origin?.type === 'MemberExpression' && origin.computed ? Nodes.as(origin.object, 'ArrayExpression')?.elements : undefined;
    const index = origin?.type === 'MemberExpression' ? program.value(origin.property)?.value : undefined;
    const element = elements !== undefined && typeof index === 'number' && !elements.some((held) => held?.type === 'SpreadElement') ? elements[index] : undefined;
    return origin?.type === 'SequenceExpression' ? supplied(program, origin.expressions.at(-1)) : (element ?? origin);
};

const watched = (program: Program, node: ESTree.CallExpression) => {
    const callee = program.origin(node.callee);
    const { source = '', name = '' } = program.builtin(callee) ?? {};
    const isFetch = program.isGlobal(callee, 'fetch');
    const at = isFetch ? 1 : OPTIONS[source]?.[name];
    const options = at === undefined ? undefined : node.arguments[at];
    const own = at === undefined ? undefined : signalOf(program, options);
    return at === undefined || node.arguments.some((argument) => argument.type === 'SpreadElement') ? undefined : { name: isFetch ? 'fetch' : name, options, isLast: node.arguments.length === at, signal: isFetch && own === null ? requested(program, node.arguments[0]) : own };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const promises = defineRules(import.meta.url, {
    'no-async-function': {
        type: 'problem',
        description: 'Report an async function whose steps Effect or a stream can hold',
        messages: { steps: 'An async function runs its steps outside Effect. Return an Effect built with `Effect.gen`, and bridge each promise through `Effect.tryPromise`', elements: 'An async generator yields its elements outside Effect. Return a `Stream`, such as `Stream.paginate` or `Stream.fromAsyncIterable`' },
        check: {
            ':matches(ArrowFunctionExpression, FunctionDeclaration, FunctionExpression)[async=true]': (node: ESTree.ArrowFunctionExpression | ESTree.Function, program) => {
                const isResult = (held: ESTree.Node): boolean => held.type === 'ReturnStatement' && held.argument !== null;
                const hasResult = node.generator && node.body !== null && program.has(node.body, isResult, Nodes.isOwn);
                return !hasResult && { node, messageId: node.generator ? 'elements' : 'steps' };
            },
        },
    },
    'no-promise-in-callback': {
        type: 'problem',
        description: 'Report a promise settled by hand into an effect callback',
        messages: { settled: 'A promise is settled into the callback by hand, return it from `Effect.tryPromise`, or feed `Stream.fromAsyncIterable` or `Queue.into`' },
        uses: { Effect: ['callback'], Stream: ['callback'] },
        member: (member, program) => {
            const register = Nodes.call(member)?.arguments[0];
            const isEffect = program.is(member, { Effect: ['callback'] });
            const settling = (Nodes.isCallable(register) ? program.reads(register.params[0]) : [])
                .flatMap((read) => program.uses(read))
                .flatMap((read) => {
                    const published = Nodes.argument(read, 0);
                    const isSettled = isEffect ? Nodes.call(read) !== undefined : program.is(published?.callee, PUBLISHES);
                    return [isEffect ? Nodes.owner(read, 'CallExpression', 'arguments') : undefined, isSettled ? Nodes.as(Nodes.closest(read, Nodes.isCallable)?.parent, 'CallExpression') : undefined];
                });
            return [...new Set(settling)].map((node) => node !== undefined && SETTLERS.has(Nodes.key(node.callee) ?? '') && { node, messageId: 'settled' });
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
        member: (member, program) => {
            const bridge = Nodes.call(member);
            const slot = bridge?.arguments[0];
            const evaluator = program.callable(slot) ?? program.callable(program.property(slot, 'try'));
            const isCancellable = bridge !== undefined && program.canCancel(bridge);
            const parameter = evaluator?.params.find((param) => param.type !== 'Identifier' || param.name !== 'this');
            const given = parameter?.type === 'RestElement' ? parameter.argument : parameter;
            const isSupplied = parameter?.type !== 'AssignmentPattern' && parameter?.type !== 'RestElement';
            const reads = program.reads(given?.type === 'AssignmentPattern' ? given.left : given);
            const label = given?.type === 'Identifier' ? given.name : 'signal';
            const field = label === 'signal' ? label : `signal: ${label}`;
            return (evaluator?.body === null || evaluator === undefined ? [] : program.all(evaluator.body, Nodes.is('CallExpression'), Nodes.isOwn)).map((node) => {
                const operation = node.type === 'CallExpression' ? watched(program, node) : undefined;
                const { name = '', options, signal } = operation ?? {};
                const observed = supplied(program, signal);
                const isForwarded = observed !== undefined && reads.some((read) => Nodes.contains(observed, read));
                const isMissing = signal === null || program.value(observed)?.value === null;
                const isUncancelled = isMissing || (signal !== undefined && (!isForwarded || program.isGlobal(Nodes.receiver(observed, 'timeout'), 'AbortSignal')));
                const isDefaulted = isForwarded && !isSupplied;

                const last = Nodes.as(node, 'CallExpression')?.arguments.at(-1);
                const properties = Nodes.as(options, 'ObjectExpression')?.properties;
                const final = properties?.some((property) => Nodes.key(property) === 'signal') === true ? undefined : properties?.at(-1);
                const canDeclare = parameter === undefined ? bridge !== undefined && evaluator !== undefined && Nodes.contains(bridge, evaluator) && !program.binds(node, 'signal') : given === parameter;
                const canPass = signal === null && canDeclare && (final !== undefined || (options === undefined && last !== undefined && operation?.isLast === true));
                const close = parameter === undefined && evaluator !== undefined ? program.source.getFirstToken(evaluator, { filter: ({ value }) => value === ')' }) : null;
                const passed = [
                    [close?.range[0], label],
                    [(final ?? last)?.range[1], final === undefined ? `, { ${field} }` : `, ${field}`],
                ] as const;
                const missed = isCancellable ? 'timeout' : 'dropped';
                return operation !== undefined && (isMissing || (isCancellable && isUncancelled) || isDefaulted) && { node, messageId: isDefaulted ? 'defaulted' : missed, data: { name }, to: canPass ? passed.flatMap(([at, text]) => (at === undefined ? [] : [{ range: [at, at], text }])) : undefined };
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { promises };
