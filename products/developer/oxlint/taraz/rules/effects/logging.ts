import type { ESTree, Fixer } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const TRACERS = { OtelTracer: ['layer', 'layerGlobal', 'layerWithoutOtelTracer'], OtlpTracer: ['layer'] };
const CONSOLE = { Logger: ['defaultLogger', 'consoleJson', 'consoleLogFmt', 'consolePretty', 'consolePrettyBrowser', 'consolePrettyTty', 'consoleStructured'] };
const LOG = { Effect: ['log', 'logDebug', 'logError', 'logFatal', 'logInfo', 'logTrace', 'logWarning'] };
const PRINT = ['log', 'debug', 'error', 'info', 'warn', 'trace'];
const REDUCE = { Array: ['reduce', 'reduceRight'], Effect: ['reduce'] };
const NATIVE_REDUCE = new Set(['reduce', 'reduceRight']);
const NATIVE = new Set([...NATIVE_REDUCE, 'map', 'forEach', 'flatMap', 'filter', 'find', 'findLast', 'findIndex', 'findLastIndex', 'some', 'every']);
const INDEXED = {
    Effect: ['forEach', 'partition', 'filter', 'findFirst', 'findFirstFilter'],
    Array: ['map', 'forEach', 'flatMap', 'filter', 'filterMap', 'some', 'every', 'partition', 'findFirst', 'findLast', 'findFirstIndex', 'findLastIndex', 'findFirstWithIndex', 'takeWhile', 'takeWhileFilter', 'dropWhile', 'dropWhileFilter', 'span', 'splitWhere'],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const logging = defineRules(import.meta.url, {
    'no-dropped-tracer-logger': {
        type: 'problem',
        description: 'Report a logger list that replaces the tracer logger of a traced program',
        messages: { dropped: { suggest: 'The composed layer replaces the tracer logger. Include `Logger.tracerLogger` or set `mergeWithExisting: true` to retain span log events' } },
        uses: { Layer: ['merge', 'mergeAll', 'provideMerge'] },
        member: (member, program) => {
            const { subject, rest = [] } = program.applied(member) ?? {};
            const layers = (program.is(member, { Layer: ['provideMerge'] }) ? [...rest, subject] : [subject, ...rest]).map((layer) => program.origin(layer));
            const isTracer = (layer: Site) => program.is(Nodes.head(layer), TRACERS);
            const provider = Nodes.as(
                layers.findLast((layer) => !isTracer(layer) && !program.is(layer, { Layer: ['empty'] })),
                'CallExpression',
            );
            const [list, options] = program.is(provider?.callee, { Logger: ['layer'] }) ? (provider?.arguments ?? []) : [];
            const loggers = Nodes.as(program.origin(list, 'unescaped'), 'ArrayExpression')?.elements;
            const merge = program.property(options, 'mergeWithExisting');
            const printsAlone = loggers?.every((entry) => program.is(Nodes.head(program.origin(entry)), CONSOLE)) === true;
            return list !== undefined && (merge === null || Nodes.isLiteral(merge, false)) && printsAlone && layers.some(isTracer) && { node: list, messageId: 'dropped', to: options === undefined ? (fixer: Fixer) => fixer.insertTextAfter(list, ', { mergeWithExisting: true }') : undefined };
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
        uses: LOG,
        member: (member, program) =>
            Nodes.call(member)?.arguments.map((node) => {
                const handler = program.parameter(node);
                const callable = handler?.position === 0 && Nodes.closest(node, Nodes.isCallable) === handler.callable ? handler.callable : undefined;
                const branch = Nodes.owner(callable, 'Property', 'value');
                const cases = Nodes.as(Nodes.owner(branch, 'ObjectExpression', 'properties')?.parent, 'CallExpression');
                const isFailure = program.is(Nodes.owner(callable, 'CallExpression', 'arguments')?.callee, { Effect: ['tapError', 'tapErrorTag', 'catch', 'catchTag'] }) || program.is(cases?.callee, { Effect: ['catchTags', ...(Nodes.key(branch) === 'onFailure' ? ['matchEffect'] : [])] });
                const isField = node.type === 'ObjectExpression' || node.type === 'ArrayExpression';
                return (isFailure || isField) && { node, messageId: isFailure ? 'failure' : 'field', captures: { $error: node }, to: isFailure ? 'Cause.fail($error)' : undefined };
            }),
        check: {
            CallExpression: ({ callee, arguments: args }, program) => {
                const isReducer = program.is(callee, REDUCE);
                const isNative = program.isNative(callee, NATIVE);
                const isPrinter = (argument: ESTree.Node): boolean => {
                    const printer = program.origin(argument);
                    return program.is(printer, { ...LOG, Console: PRINT }) || (printer?.type === 'MemberExpression' && PRINT.includes(Nodes.key(printer) ?? '') && program.isGlobal(printer.object, 'console'));
                };
                const indexed = program.is(callee, INDEXED) ? args.slice(0, 2) : args.slice(0, Number(isNative));
                const node = (isReducer ? args.slice(-1) : indexed).find(isPrinter);
                const messageId = isReducer || (isNative && NATIVE_REDUCE.has(Nodes.key(callee) ?? '')) ? 'reduce' : 'index';
                return node !== undefined && { node, messageId, captures: { $item: { type: 'Identifier', range: node.range, text: 'item' }, $print: node }, to: '($item) => $print($item)' };
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { logging };
