import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACERS = { OtelTracer: ['layer', 'layerGlobal', 'layerWithoutOtelTracer'], OtlpTracer: ['layer'] };
const CONSOLE = { Logger: ['defaultLogger', 'consoleJson', 'consoleLogFmt', 'consolePretty', 'consolePrettyBrowser', 'consolePrettyTty', 'consoleStructured'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDroppedTracerLogger = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a logger list that replaces the tracer logger of a traced program',
    messages: {
        dropped: 'The composed layer replaces the tracer logger. Include `Logger.tracerLogger` or set `mergeWithExisting: true` to retain span log events',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Layer: ['merge', 'mergeAll', 'provideMerge'] }).flatMap((member) => {
                const pair = Pipes.applied(sourceCode, member);
                const layers = pair === undefined ? [] : (Members.is(sourceCode, member, { Layer: ['provideMerge'] }) ? [...pair.rest, pair.subject] : [pair.subject, ...pair.rest]).map((layer) => Scopes.origin(sourceCode, layer));
                const tracer = (layer: (typeof layers)[number]) => Members.is(sourceCode, Nodes.head(layer), TRACERS);
                const provider = layers.findLast((layer) => !tracer(layer) && !Members.is(sourceCode, layer, { Layer: ['empty'] }));
                const [list, options] = provider?.type === 'CallExpression' && Members.is(sourceCode, provider.callee, { Logger: ['layer'] }) ? provider.arguments : [];
                const loggers = Scopes.origin(sourceCode, list, 'unescaped');
                const merge = Scopes.property(sourceCode, options, 'mergeWithExisting');
                const replaces = options === undefined || merge === null || Nodes.isLiteral(merge, false) || Scopes.isGlobal(sourceCode, options, 'undefined');
                return list !== undefined && replaces && loggers?.type === 'ArrayExpression' && loggers.elements.every((entry) => Members.is(sourceCode, Nodes.head(Scopes.origin(sourceCode, entry)), CONSOLE)) && layers.some(tracer) ? [{ node: list, messageId: 'dropped' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDroppedTracerLogger };
