import type { Fixer } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACERS = { OtelTracer: ['layer', 'layerGlobal', 'layerWithoutOtelTracer'], OtlpTracer: ['layer'] };
const CONSOLE = { Logger: ['defaultLogger', 'consoleJson', 'consoleLogFmt', 'consolePretty', 'consolePrettyBrowser', 'consolePrettyTty', 'consoleStructured'] };
const LOG = { Effect: ['log', 'logDebug', 'logError', 'logFatal', 'logInfo', 'logTrace', 'logWarning'] };
const PRINT = ['log', 'debug', 'error', 'info', 'warn', 'trace'];
const INDEXED = {
    Effect: ['forEach', 'partition', 'filter', 'findFirst', 'findFirstFilter'],
    Array: ['map', 'forEach', 'flatMap', 'filter', 'filterMap', 'some', 'every', 'partition', 'findFirst', 'findLast', 'findFirstIndex', 'findLastIndex', 'findFirstWithIndex', 'takeWhile', 'takeWhileFilter', 'dropWhile', 'dropWhileFilter', 'span', 'splitWhere'],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const logging = Rule.family(import.meta.url, {
    'no-dropped-tracer-logger': {
        type: 'problem',
        description: 'Report a logger list that replaces the tracer logger of a traced program',
        messages: {
            dropped: { suggest: 'The composed layer replaces the tracer logger. Include `Logger.tracerLogger` or set `mergeWithExisting: true` to retain span log events' },
        },
        uses: { Layer: ['merge', 'mergeAll', 'provideMerge'] },
        member: (member, { sourceCode }) => {
            const pair = Pipes.applied(sourceCode, member);
            const layers = pair === undefined ? [] : (Members.is(sourceCode, member, { Layer: ['provideMerge'] }) ? [...pair.rest, pair.subject] : [pair.subject, ...pair.rest]).map((layer) => Scopes.origin(sourceCode, layer));
            const tracer = (layer: (typeof layers)[number]) => Members.is(sourceCode, Nodes.head(layer), TRACERS);
            const provider = layers.findLast((layer) => !tracer(layer) && !Members.is(sourceCode, layer, { Layer: ['empty'] }));
            const [list, options] = provider?.type === 'CallExpression' && Members.is(sourceCode, provider.callee, { Logger: ['layer'] }) ? provider.arguments : [];
            const loggers = Scopes.origin(sourceCode, list, 'unescaped');
            const merge = Scopes.property(sourceCode, options, 'mergeWithExisting');
            const replaces = options === undefined || merge === null || Nodes.isLiteral(merge, false) || Scopes.isGlobal(sourceCode, options, 'undefined');
            return list !== undefined && replaces && loggers?.type === 'ArrayExpression' && loggers.elements.every((entry) => Members.is(sourceCode, Nodes.head(Scopes.origin(sourceCode, entry)), CONSOLE)) && layers.some(tracer)
                ? [{ node: list, messageId: 'dropped', to: options === undefined ? (fixer: Fixer) => fixer.insertTextAfter(list, ', { mergeWithExisting: true }') : undefined }]
                : [];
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
        check: {
            Program: (_, { sourceCode }) =>
                Members.uses(sourceCode, LOG)
                    .filter((member) => Members.isCore(sourceCode, member, LOG))
                    .flatMap((member) => Nodes.call(member)?.arguments ?? [])
                    .flatMap((node) => {
                        const owner = node.type === 'Identifier' ? Nodes.closest(node, Nodes.isCallable) : undefined;
                        const handler = owner?.parent;
                        const branch = handler?.type === 'Property' && handler.parent.type === 'ObjectExpression' ? handler.parent.parent : undefined;
                        const onError =
                            (handler?.type === 'CallExpression' && Members.isCore(sourceCode, handler.callee, { Effect: ['tapError', 'tapErrorTag', 'catch', 'catchTag'] })) ||
                            (branch?.type === 'CallExpression' && Members.isCore(sourceCode, branch.callee, { Effect: Nodes.key(handler) === 'onFailure' ? ['catchTags', 'matchEffect'] : ['catchTags'] }));
                        const failure = onError && owner?.params[0]?.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, node))?.name === owner.params[0];
                        return failure || Nodes.is('ObjectExpression', 'ArrayExpression')(node) ? [{ node, messageId: failure ? 'failure' : 'field', captures: { $error: node }, to: failure ? 'Cause.fail($error)' : undefined }] : [];
                    }),
            CallExpression: ({ callee, arguments: args }, { sourceCode }) => {
                const method = Nodes.key(callee) ?? '';
                const reducer = Members.isCore(sourceCode, callee, { Array: ['reduce', 'reduceRight'], Effect: ['reduce'] });
                const native = callee.type === 'MemberExpression' && ['map', 'forEach', 'flatMap', 'filter', 'find', 'findLast', 'findIndex', 'findLastIndex', 'some', 'every', 'reduce', 'reduceRight'].includes(method) && Scopes.array(sourceCode, callee.object);
                const candidates = native ? args.slice(0, 1) : [];
                const indexed = Members.isCore(sourceCode, callee, INDEXED) ? args.slice(0, 2) : candidates;
                const callback = (reducer ? args.slice(-1) : indexed).find((arg) => {
                    const printer = Scopes.origin(sourceCode, arg);
                    return Members.isCore(sourceCode, printer, LOG) || Members.isCore(sourceCode, printer, { Console: PRINT }) || (printer?.type === 'MemberExpression' && PRINT.includes(Nodes.key(printer) ?? '') && Scopes.isGlobal(sourceCode, printer.object, 'console'));
                });
                return callback === undefined ? [] : [{ node: callback, messageId: reducer || method === 'reduce' || method === 'reduceRight' ? 'reduce' : 'index', captures: { $item: { type: 'Identifier', range: callback.range, text: 'item' }, $print: callback }, to: '($item) => $print($item)' }];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { logging };
