import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|Promise|PromiseExit|Sync|SyncExit)$/u;
const UPDATE = /^(?:getAndUpdate|modify|update)\w*$/u;
const CALLBACKS = {
    Cache: ['make', 'makeWith'],
    Effect: /^(?:acquireRelease|acquireUseRelease|andThen|callback|catch\w*|filter\w*|flatMap|forEach|map|mapBoth|mapError|match\w*|onError|onExit|onInterrupt|promise|retryOrElse|suspend|sync|tap\w*|try|tryPromise|validate|withFiber)$/u,
    Layer: ['suspend', 'sync', 'syncContext'],
    Ref: UPDATE,
    Schedule: ['map', 'modifyDelay', 'tap', 'while'],
    ScopedCache: ['make', 'makeWith'],
    Stream: /^(?:callback|catch\w*|filter\w*|flatMap|map\w*|runForEach\w*|suspend|tap\w*|unfold)$/u,
    SubscriptionRef: UPDATE,
    SynchronizedRef: UPDATE,
    TxRef: UPDATE,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedRun = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a runtime started inside an effect callback',
    messages: {
        nested: '`{{name}}` starts a second runtime inside an effect callback, return the effect through `flatMap`, `suspend`, or `yield*`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: RUNNER }).flatMap((member) => {
                const callback = Nodes.closest(member, Nodes.isCallable);
                const holder = callback?.parent.type === 'Property' ? callback.parent.parent.parent : callback?.parent;
                return callback?.generator === false && holder?.type === 'CallExpression' && Members.is(sourceCode, Nodes.head(holder), CALLBACKS) && Nodes.call(member) !== undefined ? [{ node: member, messageId: 'nested', data: { name: sourceCode.getText(member) } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedRun };
