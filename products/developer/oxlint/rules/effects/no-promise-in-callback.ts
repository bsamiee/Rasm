import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPromiseInCallback = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a promise settled by hand into an effect callback', recommended: 'recommended' },
        messages: {
            settled: 'A promise is settled into the callback by hand, return it from `Effect.tryPromise`, or feed `Stream.fromAsyncIterable` or `Queue.into`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                new Set(
                    Members.uses(sourceCode, { Effect: ['callback'], Stream: ['callback'] })
                        .flatMap(({ parent }) => (parent?.type === 'CallExpression' && Nodes.isCallable(parent.arguments[0]) ? Scopes.reads(Scopes.declared(sourceCode, parent.arguments[0].params[0])) : []))
                        .flatMap((read) => Nodes.closest(read, Nodes.isCallable)?.parent ?? [])
                        .filter((call) => call.type === 'CallExpression' && SETTLERS.has(Nodes.key(call.callee) ?? '')),
                ).forEach((node) => context.report({ node, messageId: 'settled' })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPromiseInCallback };
