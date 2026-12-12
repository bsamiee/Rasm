import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDroppedTracerLogger = defineRule({
    meta: {
        type: 'problem',
        messages: {
            dropped: 'The list replaces every default logger, so spans lose their log events, add `Logger.tracerLogger` or pass `{ mergeWithExisting: true }`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const isTraced = Members.uses(sourceCode, { NodeSdk: /^layer/u, OtelTracer: /^layer/u, Otlp: /^layer/u, OtlpTracer: /^layer/u, WebSdk: /^layer/u }).length > 0;
                Members.uses(sourceCode, { Logger: isTraced ? ['layer'] : [] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const loggers = step?.subject;
                    const isMerged = Nodes.isLiteral(Nodes.property(step?.rest[0], 'mergeWithExisting'), true);
                    if (loggers?.type === 'ArrayExpression' && !isMerged && !loggers.elements.some((element) => Members.is(sourceCode, element, { Logger: ['tracerLogger'] }))) {
                        context.report({ node: loggers, messageId: 'dropped' });
                    }
                });
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDroppedTracerLogger };
