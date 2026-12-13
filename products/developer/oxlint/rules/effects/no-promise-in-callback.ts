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
        messages: {
            settled: 'A promise is settled into the callback by hand, return it from `Effect.tryPromise`, or feed `Stream.fromAsyncIterable` or `Queue.into`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                new Set(
                    Members.uses(sourceCode, { Effect: ['callback'], Stream: ['callback'] }).flatMap(({ parent }) => {
                        const register = parent?.type === 'CallExpression' ? parent.arguments[0] : undefined;
                        const sink = Nodes.isCallable(register) ? Scopes.declared(sourceCode, register.params[0]) : undefined;
                        return Scopes.reads(sink).flatMap((read) => {
                            const call = Nodes.closest(read, Nodes.isCallable)?.parent;
                            return call?.type === 'CallExpression' && SETTLERS.has(Nodes.key(call.callee) ?? '') ? [call] : [];
                        });
                    }),
                ).forEach((node) => context.report({ node, messageId: 'settled' })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPromiseInCallback };
