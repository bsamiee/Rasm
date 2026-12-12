import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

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
                Members.uses(sourceCode, { Effect: ['callback'], Stream: ['callback'] }).forEach(({ parent }) => {
                    const register = parent?.type === 'CallExpression' ? parent.arguments[0] : undefined;
                    const sink = Nodes.isCallable(register) ? Scopes.declared(sourceCode, register.params[0]) : undefined;
                    const handlers = Scopes.reads(sink).map((read) => Nodes.closest(read, Nodes.isCallable));
                    new Set(handlers).forEach((handler) => {
                        const call = handler?.parent;
                        if (call?.type === 'CallExpression' && /^(?:then|catch|finally)$/u.test(Nodes.key(call.callee) ?? '')) {
                            context.report({ node: call, messageId: 'settled' });
                        }
                    });
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPromiseInCallback };
