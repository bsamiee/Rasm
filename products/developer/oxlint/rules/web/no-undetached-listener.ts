import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADD = new Set(['addEventListener', 'addListener', 'on', 'prependListener']);
const REMOVE = new Set(['off', 'removeEventListener', 'removeListener']);
const HOSTS = new Set(['document', 'globalThis', 'process', 'self', 'window']);
const DETACHERS = new Set(['once', 'signal']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a listener on a global host that outlives its owner', recommended: 'recommended' },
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
                if (node.callee.type === 'MemberExpression' && REMOVE.has(Nodes.key(node.callee) ?? '') && handler !== undefined) {
                    removed.add(sourceCode.getText(handler));
                    if (Nodes.isCallable(handler) && Nodes.key(node.callee) !== 'removeEventListener') {
                        context.report({ node: handler, messageId: 'unmatched' });
                    }
                }
            },
            'Program:exit': () =>
                Scopes.globals(sourceCode, HOSTS)
                    .flatMap((target) => {
                        const call = target.parent?.parent;
                        const isAttached = call?.type === 'CallExpression' && ADD.has(Nodes.key(target.parent) ?? '') && Nodes.closest(call, Nodes.isCallable) !== undefined;
                        const [, handler, options] = isAttached ? call.arguments : [];
                        const isDetached = options !== undefined && (options.type !== 'ObjectExpression' || options.properties.some((property) => property.type === 'SpreadElement' || DETACHERS.has(Nodes.key(property) ?? '')));
                        return isAttached && handler !== undefined && !isDetached && !removed.has(sourceCode.getText(handler)) ? [{ node: call, target: sourceCode.getText(target) }] : [];
                    })
                    .forEach(({ node, target }) => context.report({ node, messageId: 'attached', data: { target } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
