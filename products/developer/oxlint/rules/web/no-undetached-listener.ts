import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADD = new Set(['addEventListener', 'addListener', 'on', 'prependListener']);
const REMOVE = new Set(['off', 'removeEventListener', 'removeListener']);
const HOSTS = new Set(['document', 'globalThis', 'process', 'self', 'window']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = defineRule({
    meta: {
        type: 'problem',
        messages: {
            attached: 'The listener on `{{target}}` outlives its owner, register it with `{ signal }` or remove it by the same function',
            unmatched: 'A new function never matches the one registered, pass the registered function',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const removed = new Set<string>();
        return {
            CallExpression: (node) => {
                const [, handler] = node.arguments;
                if (node.callee.type !== 'MemberExpression' || !REMOVE.has(Nodes.key(node.callee) ?? '') || handler === undefined) {
                    return;
                }
                removed.add(sourceCode.getText(handler));
                if (Nodes.isCallable(handler) && Nodes.key(node.callee) !== 'removeEventListener') {
                    context.report({ node: handler, messageId: 'unmatched' });
                }
            },
            'Program:exit': () =>
                Scopes.globals(sourceCode, HOSTS).forEach((target) => {
                    const call = target.parent?.parent;
                    if (call?.type !== 'CallExpression' || !ADD.has(Nodes.key(target.parent) ?? '') || Nodes.closest(call, Nodes.isCallable) === undefined) {
                        return;
                    }
                    const [, handler, options] = call.arguments;
                    const isDetached = options !== undefined && (options.type !== 'ObjectExpression' || options.properties.some((property) => property.type === 'SpreadElement' || /^(?:once|signal)$/u.test(Nodes.key(property) ?? '')));
                    if (handler !== undefined && !isDetached && !removed.has(sourceCode.getText(handler))) {
                        context.report({ node: call, messageId: 'attached', data: { target: sourceCode.getText(target) } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
