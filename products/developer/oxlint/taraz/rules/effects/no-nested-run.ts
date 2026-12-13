import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|Promise|PromiseExit|Sync|SyncExit)(?:With)?$/u;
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
        abandoned: 'This ManagedRuntime loses its disposal handle. Provide the layer to the effect or own the runtime with acquireRelease and disposeEffect',
        nested: '`{{name}}` starts a second runtime inside an effect callback, return the effect through `flatMap`, `suspend`, or `yield*`',
    },
    check: {
        MemberExpression: (node, { sourceCode }) => {
            const { object } = node;
            const name = Nodes.key(node) ?? '';
            const starts = name === 'contextEffect' || ((RUNNER.test(name) || name === 'context') && Nodes.call(node) !== undefined);
            return starts && object.type === 'CallExpression' && Members.isCore(sourceCode, object.callee, { ManagedRuntime: ['make'] }) ? [{ node: object, messageId: 'abandoned' }] : [];
        },
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: RUNNER })
                .filter((member) => Members.isCore(sourceCode, member, { Effect: RUNNER }))
                .flatMap((member) => {
                    const configured = Members.of(sourceCode, member)?.name.endsWith('With') === true;
                    const invocations = Scopes.uses(sourceCode, member).map(Nodes.call).filter(Nodes.is('CallExpression'));
                    return configured ? invocations.flatMap((call) => Scopes.uses(sourceCode, call).map(Nodes.call).filter(Nodes.is('CallExpression'))) : invocations;
                })
                .flatMap(({ callee }) => {
                    const callback = Nodes.closest(callee, Nodes.isCallable);
                    const nested =
                        callback?.generator === false &&
                        Scopes.uses(sourceCode, callback).some((use) => {
                            const { parent } = use;
                            const property = parent?.type === 'Property' && parent.value === use && parent.parent.type === 'ObjectExpression' ? parent.parent : undefined;
                            const holder = property?.parent ?? parent;
                            return holder?.type === 'CallExpression' && holder.arguments.some((argument) => argument === (property ?? use)) && Members.isCore(sourceCode, Nodes.head(holder), CALLBACKS);
                        });
                    return nested ? [{ node: callee, messageId: 'nested', data: { name: sourceCode.getText(callee) } }] : [];
                }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedRun };
