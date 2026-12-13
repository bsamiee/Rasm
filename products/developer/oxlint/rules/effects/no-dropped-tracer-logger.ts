import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDroppedTracerLogger = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a logger list that replaces the tracer logger of a traced program', recommended: 'recommended' },
        messages: {
            dropped: 'The list replaces every default logger, so spans lose their log events, add `Logger.tracerLogger` or pass `{ mergeWithExisting: true }`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const isTraced = Members.uses(sourceCode, { NodeSdk: /^layer/u, OtelTracer: /^layer/u, Otlp: /^layer/u, OtlpTracer: /^layer/u, WebSdk: /^layer/u }).length > 0;
                Members.uses(sourceCode, { Logger: isTraced ? ['layer'] : [] })
                    .flatMap((member) => Pipes.applied(sourceCode, member) ?? [])
                    .flatMap(({ subject, rest }) => (subject?.type === 'ArrayExpression' && !Nodes.isLiteral(Nodes.property(rest[0], 'mergeWithExisting'), true) ? [subject] : []))
                    .filter(({ elements }) => !elements.some((element) => Members.is(sourceCode, element, { Logger: ['tracerLogger'] })))
                    .forEach((node) => context.report({ node, messageId: 'dropped' }));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDroppedTracerLogger };
