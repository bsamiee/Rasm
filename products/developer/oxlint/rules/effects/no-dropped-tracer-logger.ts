import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACERS = { NodeSdk: /^layer/u, OtelTracer: /^layer/u, Otlp: /^layer/u, OtlpTracer: /^layer/u, WebSdk: /^layer/u };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDroppedTracerLogger = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a logger list that replaces the tracer logger of a traced program',
    messages: {
        dropped: 'The list replaces every default logger, so spans lose their log events, add `Logger.tracerLogger` or pass `{ mergeWithExisting: true }`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Logger: Members.uses(sourceCode, TRACERS).length > 0 ? ['layer'] : [] }).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const subject = step?.subject;
                return subject?.type === 'ArrayExpression' && !Nodes.isLiteral(Nodes.property(step?.rest[0], 'mergeWithExisting'), true) && !subject.elements.some((element) => Members.is(sourceCode, element, { Logger: ['tracerLogger'] }))
                    ? [{ node: subject, messageId: 'dropped' }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDroppedTracerLogger };
