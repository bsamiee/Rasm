import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const TRACERS = { OtelTracer: ['layer', 'layerGlobal', 'layerWithoutOtelTracer'], OtlpTracer: ['layer'] } satisfies Selector;
const CONSOLE = { Logger: ['defaultLogger', 'consoleJson', 'consoleLogFmt', 'consolePretty', 'consolePrettyBrowser', 'consolePrettyTty', 'consoleStructured'] } satisfies Selector;

const LOG = { Effect: ['log', 'logDebug', 'logError', 'logFatal', 'logInfo', 'logTrace', 'logWarning'] } satisfies Selector;
const PRINT = ['log', 'debug', 'error', 'info', 'warn', 'trace'] as const;
const REDUCE = { Array: ['reduce', 'reduceRight'], Effect: ['reduce'] } satisfies Selector;

const INDEXED = {
    Effect: ['forEach', 'partition', 'filter', 'findFirst', 'findFirstFilter'],
    Array: ['map', 'forEach', 'flatMap', 'filter', 'filterMap', 'some', 'every', 'partition', 'findFirst', 'findLast', 'findFirstIndex', 'findLastIndex', 'findFirstWithIndex', 'takeWhile', 'takeWhileFilter', 'dropWhile', 'dropWhileFilter', 'span', 'splitWhere'],
} satisfies Selector;

// --- [OPERATIONS] ----------------------------------------------------------------------

const checkMessage = (program: Program, node: ESTree.Node) => {
    const handler = program.parameter(node);
    const callable = handler?.position === 0 && Node.closest(node, Node.isCallable) === handler.callable ? handler.callable : undefined;
    const branch = Node.owner(callable, 'Property', 'value');
    const cases = Node.as(Node.owner(branch, 'ObjectExpression', 'properties')?.parent, 'CallExpression');
    const isFailure = program.is(Node.owner(callable, 'CallExpression', 'arguments')?.callee, { Effect: ['tapError', 'tapErrorTag', 'catch', 'catchTag'] }) || program.is(cases?.callee, { Effect: Node.key(branch) === 'onFailure' ? ['catchTags', 'matchEffect'] : ['catchTags'] });
    const isField = Node.is('ArrayExpression', 'ObjectExpression')(node);
    return (isFailure || isField) && { node, messageId: isFailure ? ('failure' as const) : ('field' as const), captures: { $error: node }, to: isFailure ? 'Cause.fail($error)' : undefined };
};

const checkCallback = (program: Program, callbacks: readonly ESTree.Node[], isReducer: boolean) => {
    const node = callbacks.find((callback) => {
        const printer = program.origin(callback);
        return program.is(printer, { ...LOG, Console: PRINT }) || (printer?.type === 'MemberExpression' && PRINT.some((name) => name === Node.key(printer)) && program.isGlobal(printer.object, 'console'));
    });
    return node !== undefined && { node, messageId: isReducer ? ('reduce' as const) : ('index' as const), captures: { $item: { type: 'Identifier' as const, range: node.range, text: 'item' }, $print: node }, to: '($item) => $print($item)' };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const logging = defineRules(import.meta.url, {
    'no-dropped-tracer-logger': {
        type: 'problem',
        description: 'Report a logger list that replaces the tracer logger of a traced program',
        messages: { dropped: { suggest: 'The composed layer replaces the tracer logger. Include `Logger.tracerLogger` or set `mergeWithExisting: true` to retain span log events' } },
        uses: { Layer: ['merge', 'mergeAll', 'provideMerge'] },
        member: (member, program) => {
            const { subject, rest = [] } = program.application(member) ?? {};
            const layers = (program.is(member, { Layer: ['provideMerge'] }) ? [...rest, subject] : [subject, ...rest]).map((layer) => program.origin(layer));
            const isTracer = (layer: Node) => program.is(Node.head(layer), TRACERS);
            const provider = program.construction(layers.findLast((layer) => !isTracer(layer) && !program.is(layer, { Layer: ['empty'] })));
            const { subject: list, rest: [options] = [] } = program.is(provider?.callee, { Logger: ['layer'] }) ? (provider ?? {}) : {};
            const printsAlone = program.literal(list, 'ArrayExpression')?.elements.every((entry) => program.is(program.construction(entry)?.callee, CONSOLE)) === true;
            return list !== undefined && program.isOption(options, 'mergeWithExisting', [undefined, false]) && printsAlone && layers.some(isTracer) && { node: list, messageId: 'dropped', to: options === undefined ? [{ range: [list.range[1], list.range[1]], text: ', { mergeWithExisting: true }' }] : undefined };
        },
    },
    'no-field-in-log-message': {
        type: 'problem',
        description: 'Report structured data passed inside a log message',
        messages: {
            reduce: 'The reducer passes the accumulator, item and index to the logger. Select the intended value and return the next accumulator',
            index: { suggest: 'The traversal also passes its index to the logger. Use a unary callback to log only the item' },
            failure: { suggest: 'Logging the failure as a message loses the failure channel. Log `Cause.fail(error)` or attach the intended fields with `Effect.annotateLogs`' },
            field: 'Structured data inside a log message cannot be queried, attach it with `Effect.annotateLogs` and log text or a `Cause`',
        },
        uses: { Array: [...REDUCE.Array, ...INDEXED.Array], Effect: [...LOG.Effect, ...REDUCE.Effect, ...INDEXED.Effect] },
        member: (member, program) => {
            const call = Node.call(member);
            const isReducer = program.is(member, REDUCE);
            const inputs = call?.arguments ?? [];
            return program.is(member, LOG) ? inputs.map((node) => checkMessage(program, node)) : checkCallback(program, isReducer ? inputs.slice(-1) : inputs.slice(0, 2), isReducer);
        },
        methods: [...REDUCE.Array, 'map', 'forEach', 'flatMap', 'filter', 'find', 'findLast', 'findIndex', 'findLastIndex', 'some', 'every'],
        call: ({ callee, arguments: inputs }, program) => {
            const name = program.key(callee);
            const finding = checkCallback(
                program,
                inputs.slice(0, 1),
                REDUCE.Array.some((reducer) => reducer === name),
            );
            return program.isArray(callee.object) && finding;
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { logging };
