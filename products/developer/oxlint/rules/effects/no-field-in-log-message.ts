import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFieldInLogMessage = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report structured data passed inside a log message',
    messages: {
        field: 'Structured data inside a log message cannot be queried, attach it with `Effect.annotateLogs` and log text or a `Cause`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['log', 'logDebug', 'logError', 'logFatal', 'logInfo', 'logTrace', 'logWarning'] })
                .flatMap((member) => Nodes.call(member)?.arguments ?? [])
                .filter(Nodes.is('ObjectExpression', 'ArrayExpression'))
                .map((node) => ({ node, messageId: 'field' })),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFieldInLogMessage };
