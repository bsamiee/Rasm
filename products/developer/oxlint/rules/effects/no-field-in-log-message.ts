import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFieldInLogMessage = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report structured data passed inside a log message', recommended: 'recommended' },
        messages: {
            field: 'Structured data inside a log message cannot be queried, attach it with `Effect.annotateLogs` and log text or a `Cause`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: ['log', 'logDebug', 'logError', 'logFatal', 'logInfo', 'logTrace', 'logWarning'] }).forEach(({ parent }) => {
                    const fields = parent?.type === 'CallExpression' ? parent.arguments.filter(({ type }) => type === 'ObjectExpression' || type === 'ArrayExpression') : [];
                    fields.forEach((node) => context.report({ node, messageId: 'field' }));
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFieldInLogMessage };
