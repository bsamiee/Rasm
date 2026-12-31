import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);
const PUBLISHES = { Queue: ['end', 'endUnsafe', 'fail', 'failCause', 'failCauseUnsafe', 'offer', 'offerAll', 'offerAllUnsafe', 'offerUnsafe'] } satisfies Selector;

const OPTIONS: Partial<Record<string, Partial<Record<string, number>>>> = { events: { once: 2 }, 'fs/promises': { readFile: 1, writeFile: 2 }, 'stream/promises': { finished: 1 }, 'timers/promises': { setImmediate: 1, setTimeout: 2, wait: 1 } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const signalOf = (program: Program, options: Node): ReturnType<Program['property']> => {
    const signal = program.property(options, 'signal');
    const constant = program.value(signal);
    return constant !== undefined && constant.value === undefined ? null : signal;
};

const requestSignal = (program: Program, input: Node): ReturnType<typeof signalOf> =>
    Node.acyclic<ReturnType<typeof signalOf>>(undefined, (expression, again) => {
        const origin = program.origin(expression);
        const type = program.annotation(origin);
        const request = origin?.type === 'NewExpression' && program.isGlobal(program.origin(origin.callee), 'Request') ? origin : undefined;
        const isUrl = origin?.type === 'TemplateLiteral' || typeof program.value(origin)?.value === 'string' || type?.type === 'TSStringKeyword' || (type?.type === 'TSTypeReference' && program.isUrl(type.typeName)) || program.urlInput(origin) !== undefined;
        const own = request && signalOf(program, request.arguments[1]);
        const inheritedSignal = own === null ? again(request?.arguments[0]) : own;
        return isUrl ? null : inheritedSignal;
    })(input);

const cancellableCall = (program: Program, node: ESTree.CallExpression) => {
    const callee = program.origin(node.callee);
    const { source = '', name = '' } = program.builtin(callee) ?? {};
    const isFetch = program.isGlobal(callee, 'fetch');
    const index = isFetch ? 1 : OPTIONS[source]?.[name];
    const options = index === undefined ? undefined : node.arguments[index];
    const own = index === undefined ? undefined : signalOf(program, options);
    return index === undefined || node.arguments.some((argument) => argument.type === 'SpreadElement') ? undefined : { name: isFetch ? 'fetch' : name, options, isLast: node.arguments.length === index, signal: isFetch && own === null ? requestSignal(program, node.arguments[0]) : own };
};

const resolveElement = (program: Program, node: Node): ESTree.Node | undefined => {
    const origin = program.origin(node);
    const elements = origin?.type === 'MemberExpression' && origin.computed ? Node.as(origin.object, 'ArrayExpression')?.elements : undefined;
    const index = origin?.type === 'MemberExpression' ? program.value(origin.property)?.value : undefined;
    const element = elements !== undefined && typeof index === 'number' && !elements.some((item) => item?.type === 'SpreadElement') ? elements[index] : undefined;
    return origin?.type === 'SequenceExpression' ? resolveElement(program, origin.expressions.at(-1)) : (element ?? origin);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const promises = defineRules(import.meta.url, {
    'no-async-function': {
        type: 'problem',
        description: 'Report an async function whose steps Effect or a stream can hold',
        messages: { steps: 'An async function runs its steps outside Effect. Return an Effect built with `Effect.gen`, and bridge each promise through `Effect.tryPromise`', elements: 'An async generator yields its elements outside Effect. Return a `Stream`, such as `Stream.paginate` or `Stream.fromAsyncIterable`' },
        check: {
            ':matches(ArrowFunctionExpression, FunctionDeclaration, FunctionExpression)[async=true]': (node: ESTree.ArrowFunctionExpression | ESTree.Function, program) => {
                const hasResult = node.generator && node.body !== null && program.has(node.body, Node.returnsValue, Node.isOwn);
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
            const register = Node.call(member)?.arguments[0];
            const isEffect = program.is(member, { Effect: ['callback'] });
            const settlers = (Node.isCallable(register) ? program.reads(register.params[0]) : [])
                .flatMap((read) => program.uses(read))
                .flatMap((read) => {
                    const publishCall = Node.argument(read, 0);
                    const isSettled = isEffect ? Node.call(read) !== undefined : program.is(publishCall?.callee, PUBLISHES);
                    return [isEffect ? Node.owner(read, 'CallExpression', 'arguments') : undefined, isSettled ? Node.as(Node.closest(read, Node.isCallable)?.parent, 'CallExpression') : undefined];
                });
            return [...new Set(settlers)].map((node) => node !== undefined && SETTLERS.has(Node.key(node.callee) ?? '') && { node, messageId: 'settled' });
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
            const bridge = Node.call(member);
            const slot = bridge?.arguments[0];
            const evaluator = program.callable(slot) ?? program.callable(program.property(slot, 'try'));
            const isCancellable = bridge !== undefined && program.canCancel(bridge);
            const parameter = evaluator?.params.find((param) => param.type !== 'Identifier' || param.name !== 'this');
            const binding = parameter?.type === 'RestElement' ? parameter.argument : parameter;
            const isSupplied = !Node.is('AssignmentPattern', 'RestElement')(parameter);
            const reads = program.reads(binding?.type === 'AssignmentPattern' ? binding.left : binding);
            const label = binding?.type === 'Identifier' ? binding.name : 'signal';
            const field = label === 'signal' ? label : `signal: ${label}`;
            return (evaluator?.body === null || evaluator === undefined ? [] : program.all(evaluator.body, Node.is('CallExpression'), Node.isOwn)).map((node) => {
                const operation = node.type === 'CallExpression' ? cancellableCall(program, node) : undefined;
                const { name = '', options, signal } = operation ?? {};
                const signalSource = resolveElement(program, signal);
                const isForwarded = signalSource !== undefined && reads.some((read) => Node.contains(signalSource, read));
                const isMissing = signal === null || program.value(signalSource)?.value === null;
                const isUncancelled = isMissing || (signal !== undefined && (!isForwarded || program.isGlobal(Node.receiver(signalSource, 'timeout'), 'AbortSignal')));
                const isDefaulted = isForwarded && !isSupplied;

                const last = Node.as(node, 'CallExpression')?.arguments.at(-1);
                const properties = Node.as(options, 'ObjectExpression')?.properties;
                const final = properties?.some((property) => Node.key(property) === 'signal') === true ? undefined : properties?.at(-1);
                const canDeclare = parameter === undefined ? bridge !== undefined && evaluator !== undefined && Node.contains(bridge, evaluator) && !program.binds(node, 'signal') : binding === parameter;
                const canPass = signal === null && canDeclare && (final !== undefined || (options === undefined && last !== undefined && operation?.isLast === true));
                const close = parameter === undefined && evaluator !== undefined ? program.source.getFirstToken(evaluator, { filter: ({ value }) => value === ')' }) : null;
                const insertions = [
                    [close?.range[0], label],
                    [(final ?? last)?.range[1], final === undefined ? `, { ${field} }` : `, ${field}`],
                ] as const;
                const missingId = isCancellable ? 'timeout' : 'dropped';
                return (
                    operation !== undefined && (isMissing || (isCancellable && isUncancelled) || isDefaulted) && { node, messageId: isDefaulted ? 'defaulted' : missingId, data: { name }, to: canPass ? insertions.flatMap(([offset, text]) => (offset === undefined ? [] : [{ range: [offset, offset], text }])) : undefined }
                );
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { promises };
