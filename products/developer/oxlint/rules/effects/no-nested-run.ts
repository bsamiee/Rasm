import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|Promise|PromiseExit|Sync|SyncExit)$/u;
const FIBER = new Set(['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedRun = defineRule({
    meta: {
        type: 'problem',
        messages: {
            nested: '`{{name}}` starts a second runtime inside an effect callback, return the effect through `flatMap`, `suspend`, or `yield*`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: RUNNER })
                    .filter((member) => member.parent?.type === 'CallExpression' && member.parent.callee === member)
                    .forEach((member) => {
                        const callback = Nodes.closest(member, Nodes.isCallable);
                        const holder = callback?.parent.type === 'Property' ? callback.parent.parent.parent : callback?.parent;
                        const callee = holder?.type === 'CallExpression' ? holder.callee : undefined;
                        const host = Members.of(sourceCode, callee?.type === 'CallExpression' ? callee.callee : callee);
                        if (callback?.generator === false && host !== undefined && FIBER.has(host.module) && !RUNNER.test(host.name)) {
                            context.report({ node: member, messageId: 'nested', data: { name: sourceCode.getText(member) } });
                        }
                    }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedRun };
